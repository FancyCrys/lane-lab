// Collects ranked solo/duo games from Riot's API and writes data/stats.json.
// Run: RIOT_API_KEY=RGAPI-... node collector/collect.mjs
// Needs Node 18+ (uses built-in fetch). No npm packages.
//
// Reads several servers at once. Riot counts the rate limit separately for every
// server and region, so each region gets its own worker running in parallel.

import { readFile, writeFile, mkdir } from 'node:fs/promises';
import { addMatch, buildPublic, classifyItems, cmpPatch, pruneAgg } from './aggregate.mjs';

const KEY = process.env.RIOT_API_KEY;
// Busy servers give far more games. ME1 is included so your own server counts too.
const PLATFORMS = (process.env.PLATFORMS || 'kr,euw1,na1,me1,vn2').split(',').map(s => s.trim().toLowerCase()).filter(Boolean);
const REGION_OF = {
  na1: 'americas', br1: 'americas', la1: 'americas', la2: 'americas',
  euw1: 'europe', eun1: 'europe', tr1: 'europe', ru: 'europe', me1: 'europe',
  kr: 'asia', jp1: 'asia',
  oc1: 'sea', sg2: 'sea', tw2: 'sea', vn2: 'sea',
};
// Emerald and above: the same range Blitz and most stat sites show by default.
const TIERS = (process.env.TIERS || 'EMERALD,DIAMOND').split(',').map(s => s.trim()).filter(Boolean);
const APEX = (process.env.APEX || 'true') === 'true';   // Master, Grandmaster, Challenger
const PAGES = Number(process.env.LADDER_PAGES || 2);     // 205 players per page, per division
const TIMELINE = (process.env.TIMELINE || 'true') === 'true'; // item build order and skill order
const MAX_MINUTES = Number(process.env.MAX_MINUTES || 45);
const MATCH_DAYS = Number(process.env.MATCH_DAYS || 7);
// Development and personal keys allow 100 requests per 2 minutes per server/region: one every 1.25 s.
// A production key can go faster: set REQ_INTERVAL_MS lower.
const INTERVAL = Number(process.env.REQ_INTERVAL_MS || 1250);
const DATA = new URL('../data/', import.meta.url);

if (!KEY) {
  console.error('Missing RIOT_API_KEY. Add it as a repository secret (see README).');
  process.exit(1);
}
for (const p of PLATFORMS) if (!REGION_OF[p]) { console.error(`Unknown server "${p}". Use codes like kr, euw1, na1, me1.`); process.exit(1); }

const started = Date.now();
const timeLeft = () => MAX_MINUTES * 60e3 - (Date.now() - started);
const sleep = ms => new Promise(r => setTimeout(r, ms));
const lastCall = {}; // per host
let calls = 0;

class KeyError extends Error {}

async function riot(host, path, tries = 3) {
  // Each host has its own queue: reserve the next free slot, then wait for it.
  const slot = Math.max(Date.now(), (lastCall[host] || 0) + INTERVAL);
  lastCall[host] = slot;
  if (slot > Date.now()) await sleep(slot - Date.now());
  calls++;
  let res;
  try {
    res = await fetch(`https://${host}.api.riotgames.com${path}`, { headers: { 'X-Riot-Token': KEY } });
  } catch (e) {
    if (tries > 0) { await sleep(3000); return riot(host, path, tries - 1); }
    console.log(`Skipped ${path}: ${e.message}`);
    return null;
  }
  if (res.ok) return res.json();
  if (res.status === 401 || res.status === 403) {
    throw new KeyError(`Riot refused the key (${res.status}). Development keys expire every 24 hours: make a new one at developer.riotgames.com and update the RIOT_API_KEY secret.`);
  }
  if (res.status === 404) return null;
  if (res.status === 429 && tries > 0) {
    const s = Number(res.headers.get('retry-after') || 10);
    console.log(`Rate limited on ${host}, waiting ${s}s`);
    lastCall[host] = Date.now() + s * 1000;
    await sleep(s * 1000);
    return riot(host, path, tries - 1);
  }
  if (res.status >= 500 && tries > 0) {
    await sleep(3000);
    return riot(host, path, tries - 1);
  }
  console.log(`Skipped ${path}: HTTP ${res.status}`);
  return null;
}

async function load(name, fallback) {
  try { return JSON.parse(await readFile(new URL(name, DATA), 'utf8')); } catch { return fallback; }
}
async function save(name, obj) {
  await writeFile(new URL(name, DATA), JSON.stringify(obj));
}

async function loadItems() {
  try {
    const v = (await (await fetch('https://ddragon.leagueoflegends.com/api/versions.json')).json())[0];
    const items = await (await fetch(`https://ddragon.leagueoflegends.com/cdn/${v}/data/en_US/item.json`)).json();
    const c = classifyItems(items);
    console.log(`Item list ${v}: ${c.completed.size} completed items, ${c.boots.size} boots`);
    return c;
  } catch (e) {
    console.log(`Could not load the item list (${e.message}); builds are skipped this run.`);
    return null;
  }
}

async function ladderPlayers(platform) {
  const ids = new Set();
  const Q = 'RANKED_SOLO_5x5';
  if (APEX) {
    for (const t of ['challenger', 'grandmaster', 'master']) {
      const l = await riot(platform, `/lol/league/v4/${t}leagues/by-queue/${Q}`);
      for (const e of l?.entries || []) if (e.puuid) ids.add(e.puuid);
    }
  }
  for (const tier of TIERS) {
    for (const div of ['I', 'II', 'III', 'IV']) {
      for (let page = 1; page <= PAGES; page++) {
        const l = await riot(platform, `/lol/league/v4/entries/${Q}/${tier}/${div}?page=${page}`);
        if (!l || !l.length) break;
        for (const e of l) if (e.puuid) ids.add(e.puuid);
        if (l.length < 205) break;
      }
    }
  }
  return [...ids];
}

function shuffle(a) {
  for (let i = a.length - 1; i > 0; i--) {
    const j = Math.floor(Math.random() * (i + 1));
    [a[i], a[j]] = [a[j], a[i]];
  }
  return a;
}

async function main() {
  await mkdir(DATA, { recursive: true });
  const agg = await load('agg.json', { patches: {} });
  const seen = new Set(await load('seen.json', []));
  const state = await load('state.json', {});
  if (!state.ladders) state.ladders = {};
  const items = TIMELINE ? await loadItems() : null;

  // Refresh each server's player list once a day (servers in parallel).
  await Promise.all(PLATFORMS.map(async pf => {
    const L = state.ladders[pf];
    if (L && L.list.length && Date.now() - L.at < 24 * 3600e3) return;
    console.log(`Reading the ${pf.toUpperCase()} ladder (${TIERS.join(', ')}${APEX ? ', Master+' : ''})...`);
    const list = shuffle(await ladderPlayers(pf));
    console.log(`${pf.toUpperCase()}: ${list.length} players`);
    state.ladders[pf] = { list, at: Date.now(), cursor: 0 };
  }));

  const since = Math.floor(Date.now() / 1000) - MATCH_DAYS * 86400;
  let added = 0, sinceSave = 0, saving = null;
  const perServer = {};
  const flush = async () => {
    const keep = Object.keys(agg.patches).sort(cmpPatch).reverse().slice(0, 3);
    for (const p of Object.keys(agg.patches)) if (!keep.includes(p)) delete agg.patches[p];
    pruneAgg(agg);
    await save('agg.json', agg);
    await save('seen.json', [...seen].slice(-1000000)); // a week of games at full speed
    await save('state.json', state);
    await save('stats.json', buildPublic(agg, {
      updated: new Date().toISOString(),
      platforms: PLATFORMS,
      tiers: TIERS.concat(APEX ? ['MASTER+'] : []),
    }));
    sinceSave = 0;
  };
  const maybeFlush = async () => {
    if (sinceSave < 300 || saving) return;
    saving = flush(); await saving; saving = null;
    console.log(`${added} games added so far (${calls} API calls) ${JSON.stringify(perServer)}`);
  };

  // One worker per region; it takes turns between the servers in that region.
  const regions = {};
  for (const pf of PLATFORMS) (regions[REGION_OF[pf]] ||= []).push(pf);

  async function worker(region, pfs) {
    let turn = 0, checked = 0, before = 0;
    const total = () => pfs.reduce((n, pf) => n + state.ladders[pf].list.length, 0);
    let mine = 0;
    while (timeLeft() > 60e3) {
      const live = pfs.filter(pf => state.ladders[pf].list.length);
      if (!live.length) { console.log(`${region}: no players found.`); return; }
      const pf = live[turn++ % live.length];
      const L = state.ladders[pf];
      if (L.cursor >= L.list.length) { L.cursor = 0; shuffle(L.list); }
      if (checked++ >= total()) { // went through everyone once
        checked = 1;
        if (mine === before) { console.log(`${region}: no new games from any player, stopping early.`); return; }
        before = mine;
      }
      const puuid = L.list[L.cursor++];
      const ids = await riot(region, `/lol/match/v5/matches/by-puuid/${puuid}/ids?queue=420&type=ranked&startTime=${since}&count=20`);
      for (const id of ids || []) {
        if (timeLeft() < 60e3) return;
        if (seen.has(id)) continue;
        seen.add(id);
        const m = await riot(region, `/lol/match/v5/matches/${id}`);
        if (!m || m.info?.queueId !== 420 || (m.info?.gameDuration || 0) < 300) continue;
        const tl = items ? await riot(region, `/lol/match/v5/matches/${id}/timeline`) : null;
        if (addMatch(agg, m, tl, items)) {
          added++; mine++; sinceSave++;
          const server = id.split('_')[0];
          perServer[server] = (perServer[server] || 0) + 1;
        }
        await maybeFlush();
      }
    }
  }

  try {
    await Promise.all(Object.entries(regions).map(([r, pfs]) => worker(r, pfs)));
  } catch (e) {
    if (saving) await saving;
    await flush();
    console.error(e.message);
    if (e instanceof KeyError) process.exit(1);
    throw e;
  }
  if (saving) await saving;
  await flush();
  console.log(`Done: ${added} new games ${JSON.stringify(perServer)}, ${calls} API calls, ${Math.round((Date.now() - started) / 60e3)} min`);
}

main().catch(e => { console.error(e); process.exit(1); });
