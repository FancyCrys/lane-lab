// Pure aggregation logic, no network. Used by collect.mjs and the tests.

export const ROLES = ['TOP', 'JUNGLE', 'MIDDLE', 'BOTTOM', 'UTILITY'];
const SKILL = { 1: 'Q', 2: 'W', 3: 'E' };

export function patchOf(gameVersion) {
  const p = String(gameVersion || '').split('.');
  return p.length >= 2 ? `${p[0]}.${p[1]}` : null;
}

function bump(obj, key, win) {
  const e = obj[key] || (obj[key] = [0, 0]);
  e[0] += 1;
  if (win) e[1] += 1;
}

// Rune page key: primaryStyle-p1.p2.p3.p4-subStyle-s1.s2-shard1.shard2.shard3
export function runeKey(perks) {
  if (!perks || !perks.styles) return null;
  const pri = perks.styles.find(s => s.description === 'primaryStyle');
  const sub = perks.styles.find(s => s.description === 'subStyle');
  if (!pri || !sub) return null;
  const sp = perks.statPerks || {};
  return [
    pri.style,
    pri.selections.map(s => s.perk).join('.'),
    sub.style,
    sub.selections.map(s => s.perk).join('.'),
    [sp.offense, sp.flex, sp.defense].join('.'),
  ].join('-');
}

export function spellKey(a, b) {
  return [a, b].sort((x, y) => x - y).join('.');
}

// Sorts Data Dragon's item.json into the groups the build stats need.
export function classifyItems(itemJson) {
  const completed = new Set(), boots = new Set(), trinket = new Set();
  for (const [id, it] of Object.entries(itemJson.data || {})) {
    const tags = it.tags || [];
    if (tags.includes('Trinket')) { trinket.add(Number(id)); continue; }
    if (it.maps && it.maps['11'] === false) continue;
    if (it.requiredChampion || it.requiredAlly) continue;
    const total = it.gold?.total || 0;
    if (tags.includes('Boots') && (it.from || []).includes('1001')) { boots.add(Number(id)); continue; }
    if (tags.includes('Consumable')) continue;
    if (total >= 2000 && !(it.into && it.into.length)) completed.add(Number(id));
  }
  return { completed, boots, trinket };
}

// From a match timeline: what each player bought (in order) and their skill level-ups.
export function readTimeline(timeline, items) {
  const out = {};
  const get = pid => out[pid] || (out[pid] = { buys: [], skills: [] });
  for (const f of timeline?.info?.frames || []) {
    for (const e of f.events || []) {
      if (e.type === 'ITEM_PURCHASED') get(e.participantId).buys.push({ id: e.itemId, t: e.timestamp });
      else if (e.type === 'ITEM_UNDO' && e.beforeId) {
        const b = get(e.participantId).buys;
        for (let i = b.length - 1; i >= 0; i--) if (b[i].id === e.beforeId) { b.splice(i, 1); break; }
      } else if (e.type === 'SKILL_LEVEL_UP' && e.levelUpType !== 'EVOLVE') get(e.participantId).skills.push(e.skillSlot);
    }
  }
  const res = {};
  for (const [pid, d] of Object.entries(out)) {
    const start = d.buys.filter(b => b.t < 60000 && !items.trinket.has(b.id)).map(b => b.id).sort((a, b) => a - b);
    const done = [];
    let boots = null;
    for (const b of d.buys) {
      if (items.boots.has(b.id)) { if (!boots) boots = b.id; continue; }
      if (items.completed.has(b.id) && !done.includes(b.id)) done.push(b.id);
    }
    res[pid] = {
      start: start.length ? start.join('.') : null,
      core: done.length >= 3 ? done.slice(0, 3).join('.') : null,
      two: done.length >= 2 ? done.slice(0, 2).join('.') : null, // first two items: names the build type
      late: done.slice(3, 6),
      boots,
      skills: skillKey(d.skills),
    };
  }
  return res;
}

// "QWE-QEW": the first three skills taken, then the order Q/W/E get maxed.
export function skillKey(slots) {
  const s = slots.filter(x => x >= 1 && x <= 4);
  if (s.length < 9) return null;
  const first = s.slice(0, 3).filter(x => x <= 3).map(x => SKILL[x]).join('');
  const cnt = { 1: 0, 2: 0, 3: 0 }, reached = { 1: [], 2: [], 3: [] };
  s.slice(0, 15).forEach((x, i) => { if (x <= 3) { cnt[x]++; reached[x][cnt[x]] = i; } });
  const prio = [1, 2, 3].sort((a, b) => cnt[b] - cnt[a] || (reached[a][cnt[a]] ?? 99) - (reached[b][cnt[b]] ?? 99));
  return first.length === 3 ? `${first}-${prio.map(x => SKILL[x]).join('')}` : null;
}

// Adds one match into agg (mutates). Returns true if counted.
// agg shape: { patches: { [patch]: { games, champs: { [champId]: { [role]: { g, w, runes, spells, vs, team, start, core, boots, items, skills } } } } } }
export function addMatch(agg, match, timeline = null, items = null) {
  const info = match && match.info;
  if (!info || info.queueId !== 420) return false;
  if ((info.gameDuration || 0) < 300) return false; // remakes
  const patch = patchOf(info.gameVersion);
  if (!patch) return false;
  const P = agg.patches[patch] || (agg.patches[patch] = { games: 0, champs: {} });
  const parts = info.participants || [];
  const tl = timeline && items ? readTimeline(timeline, items) : {};
  const byRole = {};
  for (const p of parts) {
    if (!ROLES.includes(p.teamPosition)) continue;
    (byRole[p.teamPosition] || (byRole[p.teamPosition] = [])).push(p);
  }
  for (const p of parts) {
    const role = p.teamPosition;
    if (!ROLES.includes(role)) continue;
    const c = P.champs[p.championId] || (P.champs[p.championId] = {});
    const s = c[role] || (c[role] = { g: 0, w: 0, runes: {}, spells: {}, vs: {} });
    s.g += 1;
    if (p.win) s.w += 1;
    const rk = runeKey(p.perks);
    if (rk) bump(s.runes, rk, p.win);
    bump(s.spells, spellKey(p.summoner1Id, p.summoner2Id), p.win);
    const opp = (byRole[role] || []).find(o => o.teamId !== p.teamId);
    if (opp) bump(s.vs, opp.championId, p.win);
    // what people pick against this specific lane opponent ("matchup builds")
    const vsOf = (k) => { const m = s[k] || (s[k] = {}); return m[opp.championId] || (m[opp.championId] = {}); };
    if (opp) {
      const pri = p.perks?.styles?.find(x => x.description === 'primaryStyle'), sub = p.perks?.styles?.find(x => x.description === 'subStyle');
      if (pri && sub && pri.selections?.[0]) bump(vsOf('vsr'), `${pri.selections[0].perk}.${sub.style}`, p.win);
      bump(vsOf('vss'), spellKey(p.summoner1Id, p.summoner2Id), p.win);
    }
    // against every enemy, not just the lane opponent (for "good into their whole team")
    for (const o of parts) if (o.teamId !== p.teamId && ROLES.includes(o.teamPosition)) bump(s.team || (s.team = {}), o.championId, p.win);
    const b = tl[p.participantId];
    if (b) {
      s.bg = (s.bg || 0) + 1; // games with build data
      if (b.start) bump(s.start || (s.start = {}), b.start, p.win);
      if (b.core) bump(s.core || (s.core = {}), b.core, p.win);
      if (b.two && opp) bump(vsOf('vsb'), b.two, p.win);
      if (b.boots) bump(s.boots || (s.boots = {}), b.boots, p.win);
      for (const it of b.late) bump(s.items || (s.items = {}), it, p.win);
      if (b.skills) bump(s.skills || (s.skills = {}), b.skills, p.win);
    }
  }
  P.games += 1;
  return true;
}

// Keeps the big working file small enough: drops options nobody plays.
export function pruneAgg(agg) {
  for (const P of Object.values(agg.patches)) for (const roles of Object.values(P.champs)) for (const s of Object.values(roles)) {
    for (const k of ['runes', 'core', 'start', 'skills']) if (s[k]) s[k] = top(s[k], 60);
    for (const k of ['vsb', 'vsr', 'vss']) if (s[k]) for (const o of Object.keys(s[k])) s[k][o] = top(s[k][o], 8);
  }
}

// Builds the smaller public file the app reads.
export function buildPublic(agg, meta) {
  const patches = Object.keys(agg.patches).sort(cmpPatch).reverse().slice(0, 2);
  const out = { ...meta, patches: {} };
  for (const pt of patches) {
    const P = agg.patches[pt];
    const champs = {};
    for (const [cid, roles] of Object.entries(P.champs)) {
      for (const [role, s] of Object.entries(roles)) {
        if (s.g < 5) continue;
        const o = { g: s.g, w: s.w, runes: top(s.runes, 12), spells: top(s.spells, 8), vs: Object.fromEntries(Object.entries(s.vs).filter(([, v]) => v[0] >= 2)), team: Object.fromEntries(Object.entries(s.team || {}).filter(([, v]) => v[0] >= 3)) };
        // matchup builds/runes/spells: per opponent, the 3 most played (3+ games)
        for (const k of ['vsb', 'vsr', 'vss']) if (s[k]) {
          const m = {};
          for (const [opp, opts] of Object.entries(s[k])) { const kept = Object.fromEntries(Object.entries(top(opts, 3)).filter(([, v]) => v[0] >= 3)); if (Object.keys(kept).length) m[opp] = kept; }
          if (Object.keys(m).length) o[k] = m;
        }
        if (s.bg) Object.assign(o, { bg: s.bg, start: top(s.start || {}, 6), core: top(s.core || {}, 10), boots: top(s.boots || {}, 6), items: top(s.items || {}, 16), skills: top(s.skills || {}, 5) });
        (champs[cid] || (champs[cid] = {}))[role] = o;
      }
    }
    out.patches[pt] = { games: P.games, champs };
  }
  return out;
}

function top(obj, n) {
  return Object.fromEntries(Object.entries(obj).sort((a, b) => b[1][0] - a[1][0]).slice(0, n));
}

export function cmpPatch(a, b) {
  const [a1, a2] = a.split('.').map(Number);
  const [b1, b2] = b.split('.').map(Number);
  return a1 - b1 || a2 - b2;
}
