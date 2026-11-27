<p align="center"><img src="docs/icon.png" width="128" alt="Ghat Roads icon"></p>

# Ghat Roads

**மலைப்பாதை · ചുരം · ಘಾಟಿ ರಸ್ತೆ · ఘాట్ రోడ్డు**

A night drive up the ghat roads of South India, in neon. You drive an electric car (or ride an electric bike: press `V`) through hairpin bends, tunnels and cable bridges, past lorries that say SOUND HORN, KSRTC buses, cows, stray dogs and the odd elephant, while the sky, the disco-ball moon and the northern lights move to whatever music your Mac is playing.

Every road is new each time and is named after a real ghat: Kalhatti, Kolli Hills, Valparai, Thamarassery Churam, Agumbe, Tirumala and more. The milestones are in Tamil, Malayalam, Kannada or Telugu and English by turns.

![Screenshots](docs/screenshots.jpg)

## What you need

- A Mac with Apple Silicon (M1 or newer). It does not run on Intel Macs.
- macOS 14 (Sonoma) or newer. It was built and tested on macOS 26; it should run on 14 and 15 but has not been tried there.
- A trackpad is best. A keyboard works too.

## Install (the easy way, one line)

1. Open **Terminal** (press `Cmd` + `Space`, type `Terminal`, press `Return`).
2. Paste this line and press `Return`:

```bash
curl -L -o /tmp/GhatRoads.zip https://github.com/snb-cpu/ghat-roads/releases/latest/download/GhatRoads-mac-apple-silicon.zip && ditto -x -k /tmp/GhatRoads.zip /Applications && open "/Applications/Ghat Roads.app"
```

That downloads the game, puts **Ghat Roads** in your Applications folder and starts it. Next time, open it from Applications or Launchpad like any other app.

## Install (by hand)

1. Download **GhatRoads-mac-apple-silicon.zip** from the [latest release](https://github.com/snb-cpu/ghat-roads/releases/latest).
2. Double-click the zip, then drag **Ghat Roads** into your **Applications** folder.
3. Open it. macOS will say it cannot check the app, because it is not signed with a paid Apple developer certificate. To allow it:
   - **macOS 15 and newer:** click **Done**, open **System Settings › Privacy & Security**, scroll down to the message about Ghat Roads and click **Open Anyway**.
   - **macOS 14:** right-click the app, choose **Open**, then **Open** again.

   If you would rather use Terminal, this one line does the same thing:

```bash
xattr -dr com.apple.quarantine "/Applications/Ghat Roads.app"
```

You only need to do this once.

## The first time you open it

- macOS asks whether Ghat Roads may **record system audio**. Click **Allow**. This is how the game hears your music. It only measures how loud the bass, mids and treble are, to move the lights. Nothing is recorded, saved or sent anywhere, and the game has no network code at all.
- If you clicked "Don't Allow" by mistake: open **System Settings › Privacy & Security › Screen & System Audio Recording**, turn on **Ghat Roads** under "System Audio Recording Only", then quit and reopen the game.
- A card with the controls shows for the first few seconds. Press `?` any time to see it again.

## How to drive

| | Trackpad | Keyboard |
|---|---|---|
| Steer | left half of the trackpad: slide left and right | `←` `→` or `A` `D` |
| Accelerate | right half: slide up | `↑` or `W` |
| Brake | right half: slide down | `↓` or `S` |
| Coast (the motor brakes for you) | right half: rest in the middle | let go |

| Key | What it does |
|---|---|
| hold `Shift` | boost: full throttle, 60% more power and a higher top speed |
| `[` `]` or `Q` `E` | less or more regen (how hard the motor brakes when you lift; 4 is one-pedal driving) |
| `Space` | horn: traffic just ahead in your lane moves over |
| `V` | car or bike |
| `R` | a new road on another ghat |
| `F` | full screen |
| `Esc` | settings (also pauses) |
| `?` | the controls card |
| `T` | head tracking on or off (uses the camera; off until you turn it on) |
| `B` | flash the sky lights |
| `H` | trackpad haptics on or off |

A small heads-up display uses the same drawing code as the HUD project. In the car, a tiny orange LED strip low on the windshield shows your speed, and the name of the song when a new one starts. On the bike, a small OLED in the helmet visor shows your speed, with the song (or the ghat's name) along its top; no maps on either; its three LEDs flash red and blue when you are too fast for the bend. Song names come from Spotify, Music, or a YouTube / YouTube Music tab in Brave, Chrome or Safari; macOS asks once whether Ghat Roads may read each one. On the bike the view leans into the bends.

The shoulder lines are a speed gauge: they turn from blue to red when you are too fast for the bend ahead. We drive on the left, as in India.

## Music

Play a song in any app (Spotify, Apple Music, YouTube in a browser). The game listens to the Mac's own sound, so it works at any volume and with headphones.

- **Bluetooth speakers or headphones** play sound a little late. The game reads how late and holds the lights back to match. If they still look early, raise **Settings › Screen & Sound › Music lights later by (Bluetooth)**.
- If the sky is too busy or too quiet for your taste, **Settings › Music Lights** has a flash threshold, the drone-show equaliser height and the northern lights.

## If something is off

- **The lights do not move to the music.** Check the permission above, then quit and reopen. The line above the trackpad picture at the bottom left says `MUSIC (live)` when it can hear.
- **The trackpad does not steer.** Click once on the game window so it is the active app.
- **"Ghat Roads is damaged and can't be opened".** Run the `xattr` line from "Install (by hand)".
- **It runs slowly.** In Settings, set Frame rate to 60, Edge smoothing to 2× or Off, and Draw distance to Near.
- **I want the default settings back.** Settings › Defaults, or in Terminal: `defaults delete com.snb-cpu.ghatroads`

## Privacy

The game has no network code. It does not record, save or send audio or video. The audio it hears is reduced on the spot to a few loudness numbers that drive the lights. The camera is used only if you turn on head tracking, to find where your face is, and no picture is kept.

## Removing it

Drag **Ghat Roads** from Applications to the Trash. To remove its saved settings too: `defaults delete com.snb-cpu.ghatroads`

## Build it yourself

You need the Xcode command line tools (`xcode-select --install`).

```bash
git clone https://github.com/snb-cpu/ghat-roads.git
cd ghat-roads
./build-app.sh
```

The app and the zip land in `dist/`. To run straight from the source while you change it:

```bash
swift build -c release && .build/release/GhatRoads
```

The game is `Sources/GhatRoads/main.swift` (SceneKit), plus `HUDLayout.swift` (the cockpit, the helmet visor and the two HUD displays) and `HUDAssets.swift` (the HUD project's LED/OLED drawing code and fonts, embedded and run with JavaScriptCore). Nothing is downloaded and there are no asset files: the roads, vehicles, signs, sky and sounds are all generated by the code. It carries its own checks, for example `.build/release/GhatRoads --settingstest`, `--roadtest`, `--traffictest`, `--incidenttest`, `--eqtest`.

## On the road

- Named ghats from Tamil Nadu, Kerala, Karnataka, Andhra Pradesh and Telangana, with hairpin boards numbered the way the real roads number them ("HAIRPIN BEND 7/36" on Kalhatti).
- Welcome arches shaped like temple towers, coconut palms in the valleys, power lines, tunnels, galleries and cable bridges over ravines.
- Roadside boards: Kumbakonam degree coffee, meals ready, tender coconut, "do not feed monkeys", elephant crossing.
- Traffic: bikes, autos, taxis, hatchbacks, KSRTC / TNSTC / APSRTC buses, decorated lorries (SOUND HORN, AMMA APPA THUNAI, NAMMA KARNATAKA, ENTE KERALAM, HORN OK PLEASE), tractors, and drivers who overtake and indicate the way they do at home.
- Things in the way: craters, people crossing, pile-ups, breakdowns, a road fight, cows, herds, sleeping dogs and elephants.
