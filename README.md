# Garmin Running (Niblet App)

A [Niblet](https://www.heyniblet.com/) 64×32 pixel display app that shows your **Weekly Running Total**, **Last Run**, and **Body Battery** directly from the official [Garmin Connect Personal API](https://developer.garmin.com/gc-developer-program/personal/personal-api)—no external bridge server required.

## Display Modes

- **Cycle All** *(default)* — Rotates through Weekly Total, Last Run, and Body Battery (~4s each).
- **Weekly Running Total** — Weekly distance total, run count, 7-day bar chart (today highlighted), weekly goal progress bar, and total run time.
- **Last Run** — Distance, average pace, duration, average heart rate, calories, and relative date (`TODAY`, `YEST`, or date).
- **Body Battery** — Current Body Battery score & dynamic color gauge, `+charged` / `-drained`, daily high, and resting heart rate.
- **Compact All-in-One** — Weekly total + goal bar, last run, and Body Battery on a single static frame.

## Setup

1. **Generate a Garmin Personal API Key** in Garmin Connect Web under **Personal API** settings.
2. **Preview locally** with the [Niblet CLI](https://docs.heyniblet.com/):
   ```bash
   niblet serve .
   ```
   *(If no API key is entered, the app renders realistic demo data.)*
3. **Validate & deploy to your Niblet:**
   ```bash
   niblet apps validate .
   niblet apps push .
   niblet apps install .
   ```

## Configuration

| Setting | Description | Default |
| :--- | :--- | :--- |
| `api_key` | Garmin Personal API Key (`user`-owned secret) | *(required for live data)* |
| `view_mode` | `cycle`, `weekly`, `last_run`, `body_battery`, `summary` | `cycle` |
| `units` | `mi` or `km` | `mi` |
| `weekly_goal` | Weekly distance target (`0` hides goal bar) | `30` |
| `week_start` | `monday` or `sunday` | `monday` |
| `all_activities_last` | Show latest activity of any type instead of runs only | `false` |
| `location` | Location picker for local timezone (today/week boundaries) | `America/New_York` |

## Security & Privacy

Your Garmin Personal API Key is configured as a `user`-owned secret credential in `manifest.yaml` and `schema.star` and is never stored in source code. The app only communicates with `personal.connectapi.garmin.com`.
