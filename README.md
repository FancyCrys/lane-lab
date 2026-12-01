# Lane Lab: League matchups on your iPhone

Pick your lane, your champion and the enemy laner. Lane Lab shows:

- the matchup winrate,
- the best and worst picks into that enemy,
- builds listed like Blitz: build types (Crit, Lethality, Bruiser, AP…) with their key items, games and winrate, plus **matchup builds, runes and spells** against your lane opponent; tap one for the full build (core order, starting items, boots, later items, skill order) or full rune page,
- the recommended runes and summoner spells, plus the winrate of any you choose,
- a tier list for each lane.

The stats come from Emerald+ ranked solo/duo games on **Korea, EUW, NA, Vietnam and Middle East**, collected by Riot's official API every 3 hours. The big servers give far more games than ME alone, so the numbers are much more reliable.

**How "recommended" is picked (like Blitz):** an option only counts if at least 8% of players on that champion use it. Among those, the one with the best winrate wins. A rune page that went 5–0 can't top the list. Champions, runes and spells load live from Riot's Data Dragon, so new champions and patch changes appear automatically.

Everything runs free on GitHub: a scheduled job collects games and works out the winrates, and GitHub Pages hosts the app.

---

## Setup (about 20 minutes, done once)

### 1. Get a Riot API key
1. Go to **developer.riotgames.com** and sign in with your Riot (League) account.
2. On the dashboard, under **Development API Key**, tick the box and click **Regenerate API Key**.
3. Copy the key. It starts with `RGAPI-`.

> A development key **expires every 24 hours**. To stop renewing it, click **Register Product → Personal API Key** on the same site and describe the app, for example: "Personal app that shows ranked matchup winrates and builds on my phone". Approval can take a few days or more. Once approved, that key doesn't expire. Until then, update the secret (step 3) each day you want new data.

### 2. Put the files on GitHub
1. Create a free account at **github.com** if you don't have one.
2. Click **+ → New repository**. Name it `lane-lab`, select **Public** (Pages is free for public repos), and click **Create repository**.
3. Click **uploading an existing file**. Drag in everything from this folder **except the `bridge` folder**, which stays on your PC: `index.html`, `manifest.webmanifest`, both icons, `README.md`, and the `collector` and `data` folders, then click **Commit changes**.
4. Now add the schedule file. Its folder starts with a dot, which most computers hide, so it's easiest to create it by hand:
   **Add file → Create new file**. For the name, type `.github/workflows/collect.yml`, then paste the contents of `collect.yml` (there's a visible copy next to this README). Click **Commit changes**.
   (On a Mac, Cmd + Shift + . shows hidden folders if you'd rather drag it in.)

### 3. Add your key as a secret
In the repository: **Settings → Secrets and variables → Actions → New repository secret**.
- Name: `RIOT_API_KEY`
- Secret: your `RGAPI-...` key

Your key stays private. It never appears in the app or the files.

### 4. Turn on the website
**Settings → Pages**. Under *Build and deployment*, set Source to **Deploy from a branch**, Branch to **main** and folder to **/ (root)**, then click **Save**.
After a minute your app is live at `https://YOUR-USERNAME.github.io/lane-lab/`.

### 5. Run the first collection
**Actions** tab → if asked, click **I understand my workflows, go ahead and enable them** → **Collect ranked games** → **Run workflow**.
Each run collects for about 2 hours 45 minutes, reading the servers in parallel, then saves. When a run finishes it starts the next one by itself, so it collects non-stop: roughly 100,000 games a day. (The 3-hour schedule is only a backup, because GitHub often skips scheduled runs.) The first numbers appear after the first run finishes. (Public repos get GitHub Actions time for free.)

### 6. Add it to your iPhone
Open your Pages link in **Safari** → tap **Share** → **Add to Home Screen**. It opens full screen like an app.

---

## Play from your phone (Lane Lab Bridge)

The League client only accepts commands from the PC it runs on, so a small helper runs on your PC and passes your taps to it. It's built into Windows (PowerShell), so there's nothing to install.

1. Copy the `bridge` folder anywhere on your **Windows** PC, for example your Desktop.
2. Double-click **Start Lane Lab Bridge.bat**. A window opens and shows a link like `http://192.168.1.20:8710/?k=...`.
   - If Windows asks about the firewall, tick **Private networks** and click **Allow**.
   - If a blue "Windows protected your PC" box appears, click **More info → Run anyway**.
3. On your iPhone, on the **same Wi-Fi**, open that link in Safari, then **Share → Add to Home Screen**.
4. Also paste the link into **Lane Lab → Settings → Accept games from your phone**. A **Queue** button then appears at the top of Lane Lab.

What you can do from the phone:
- **Accept or Decline** when a match is found (you have about 10 seconds).
- **Find match** from your lobby, and **Leave queue**.
- **Auto-accept:** your PC accepts every match by itself. This is the most reliable option, because it works even if your phone is in your pocket.
- **Phone notification:** a push notification when a match pops, even with your phone locked. Install the free **ntfy** app from the App Store, tap **+**, and subscribe to the topic name shown on the Queue page. Then turn the switch on. Tapping the notification opens the Queue page.
- **Sound:** a chime while the Queue page is open, when a match pops and when it's your turn to pick.

**One app for everything:** add the bridge link to your Home Screen and use it as your Lane Lab app. The **Play** tab handles queue and champion select. The **Stats** tab opens the full Lane Lab (tier list, matchups, builds), already set to your champion and lane opponent during champ select.

**Champion select from your phone:**
- See both teams, everyone's picks and hovers, the bans and the timer.
- A **Recommended for you** card shows the 3 best picks, with their winrate against the enemy laner.
- When it's your turn, champions are sorted best first: if the enemy laner is already picked, by winrate against them; otherwise by winrate in your lane. Tap one to hover it (your team sees it), then tap **Lock in** or **Ban**.
- **Swaps:** under each teammate, tap **Swap lane**, **Swap order** or **Trade** (when the client allows it). When a teammate asks you, a banner shows what you'd get, with **Accept** and **Decline**, and your phone chimes. After a lane swap, the recommendations switch to your new lane.
- **Auto runes and spells** (on by default): the moment you lock in, the recommended runes and spells are set for you, like Blitz. Turn it off at the bottom of the Play tab.
- Once you have a champion: **Set runes** makes a "Lane Lab" rune page with the recommended runes, **Set spells** sets the recommended spells (keeping Flash on the key you already use), and **Set build** adds the recommended items as a page in the in-game shop.
- The recommendations come from your Lane Lab site. The bridge assumes it's at `https://fancycrys.github.io/lane-lab/`. If yours is different, edit `siteUrl` in `bridge-config.json` and restart the bridge.
- If all your rune page slots are full, Set runes replaces the page you have selected (only pages you made, never the built-in ones).

**It updates itself:** the bridge loads its phone page from your Lane Lab site (`bridge/page.html`), so changes to the phone screens reach you without replacing files on your PC. Only changes to how it talks to the League client need a new `bridge.ps1`.

**Start it automatically, hidden:** once the bridge has worked one time (so the firewall question is answered), double-click **Start with Windows (hidden).bat**. From then on, the bridge starts invisibly whenever you sign in to Windows and connects as soon as you open League. Don't move the folder afterwards. To undo, double-click **Stop starting with Windows.bat**.

If you don't use that, keep the bridge window open while you play. The link includes a private key, so don't share it: anyone with it on your Wi-Fi could accept or decline your games. Your settings and key are saved in `bridge-config.json` next to the script. Delete that file to get a new key.

**If the phone says "Can't reach your PC":** check that both are on the same Wi-Fi network and that the bridge window is open. Also check that Windows set your Wi-Fi as a **Private** network (Settings → Network & internet → Wi-Fi → your network → Network profile type: Private). The bridge listens on port 8710 only.

The bridge uses the League client's local API, the same way Blitz, Porofessor and other approved companion apps do. It only does something when you tap it, or when the auto-accept you switched on does. It never shows hidden player names.

---

## Good to know
- **More data = better numbers.** A matchup needs a few dozen games before its winrate means much. Lane Lab hides matchups under 10 games by default (you can change this in Settings). Small samples are also pulled toward 50% when sorting.
- **New patch:** stats are kept per patch. Early in a patch, while the new one has fewer than 1,500 games, the app automatically combines it with the previous patch. You can pick a patch yourself in Settings.
- **Choosing servers:** in `.github/workflows/collect.yml`, `PLATFORMS: kr,euw1,na1,me1,vn2` sets which servers are read. Riot's speed limit is per region: Americas (`na1`, `br1`, `la1`, `la2`), Europe (`euw1`, `eun1`, `tr1`, `me1`), Asia (`kr`, `jp1`) and South-East Asia (`vn2`, `sg2`, `tw2`, `oc1`). All four regions are already used, so adding another server spreads the same speed over more servers rather than adding games. To include lower ranks, change `TIERS` to `PLATINUM,EMERALD,DIAMOND`.
- **Where progress is kept:** the collector's working files (every game counted so far) are on a separate `store` branch that's overwritten each run, so your repo doesn't grow forever. Only `data/stats.json` is on `main`. Don't delete the `store` branch, or counting starts over.
- **Builds fill in more slowly** than winrates: the build order comes from each game's timeline, which costs a second request per game.
- **If a run fails** with "Riot refused the key", your development key expired. Make a new one and update the secret (step 3).
- **Personal key vs production key:** a personal key has the same speed limits as the development key, it just doesn't expire. Only a production key (for public apps) is faster; with one, add `REQ_INTERVAL_MS: 100` under `env:` in the workflow.
- GitHub pauses scheduled jobs in repos with no activity for 60 days. The collector's own commits normally keep it active. If it ever pauses, re-enable it from the Actions tab.

## Files
| File | What it does |
|---|---|
| `index.html` | The app |
| `collector/collect.mjs` | Gets ladder players and ranked games (with timelines) from Riot, several servers at once |
| `collector/aggregate.mjs` | Counts winrates for champions, matchups, rune pages, spells, builds and skill orders |
| `.github/workflows/collect.yml` | Runs the collector every 3 hours and saves the results |
| `data/stats.json` | The numbers the app reads (created by the first run) |
| `bridge/bridge.ps1` | Runs on your PC: talks to the League client and serves the phone Queue and champion select page |
| `bridge/Start Lane Lab Bridge.bat` | Double-click to start the bridge |
| `bridge/Start with Windows (hidden).bat` | Makes the bridge start hidden every time Windows starts |
| `bridge/Stop starting with Windows.bat` | Undoes that and stops the bridge |
| `bridge/autostart.ps1` | Used by the two files above |

Lane Lab isn't endorsed by Riot Games and doesn't reflect the views or opinions of Riot Games or anyone officially involved in producing or managing League of Legends.
