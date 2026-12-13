"""
Garmin Running — Niblet app powered by the Garmin Connect Personal API.

Displays Weekly Running Total (with 7-day chart & goal bar), Latest Run,
and Body Battery (with charge/drain & resting HR).
"""

load("cache.star", "cache")
load("encoding/json.star", "json")
load("hash.star", "hash")
load("http.star", "http")
load("render.star", "render")
load("schema.star", "schema")
load("time.star", "time")

DEFAULT_TIMEZONE = "America/New_York"

GARMIN_BASE = "https://personal.connectapi.garmin.com"
TOKEN_URL = GARMIN_BASE + "/personalapitoken-service/personal-api/personal-api-key/token"
ACTIVITIES_URL = GARMIN_BASE + "/activitylist-service/activities/search/activities"
SUMMARY_URL = GARMIN_BASE + "/usersummary-service/usersummary/daily"

TOKEN_TTL = 21600  # 6 hours (Garmin Personal API JWT lasts 24h)
DATA_TTL = 300  # 5 minutes

# Colors
C_BG = "#000000"
C_BLUE = "#00A8E8"
C_GREEN = "#22E584"
C_AMBER = "#F59E0B"
C_RED = "#FF4D5A"
C_WHITE = "#FFFFFF"
C_LIGHT = "#CBD5E1"
C_MUTED = "#7C8FA6"
C_TRACK = "#1E293B"
C_BORDER = "#64748B"

WEEKDAYS_MON = {"Mon": 0, "Tue": 1, "Wed": 2, "Thu": 3, "Fri": 4, "Sat": 5, "Sun": 6}
WEEKDAYS_SUN = {"Sun": 0, "Mon": 1, "Tue": 2, "Wed": 3, "Thu": 4, "Fri": 5, "Sat": 6}
MONTHS = {
    "01": "JAN",
    "02": "FEB",
    "03": "MAR",
    "04": "APR",
    "05": "MAY",
    "06": "JUN",
    "07": "JUL",
    "08": "AUG",
    "09": "SEP",
    "10": "OCT",
    "11": "NOV",
    "12": "DEC",
}

def main(config):
    api_key = (config.get("api_key") or "").strip()
    view_mode = config.get("view_mode") or "cycle"
    units = config.get("units") or "mi"
    week_start = config.get("week_start") or "monday"
    tz = resolve_timezone(config)
    goal = parse_float(config.get("weekly_goal") or "30", 30.0)
    include_all_last = config.bool("all_activities_last", False)

    now = time.now().in_location(tz)
    utc_noon = time.time(year = now.year, month = now.month, day = now.day, hour = 12, location = "UTC")
    today_str = now.format("2006-01-02")
    yesterday_str = (utc_noon - time.parse_duration("24h")).format("2006-01-02")
    week_dates = get_week_dates(now, utc_noon, week_start)

    if not api_key:
        data = get_demo_data(today_str)
        return render_app(data, view_mode, units, goal, today_str, yesterday_str, week_dates, is_demo = True)

    token, err = get_access_token(api_key, force_refresh = False)
    if err:
        return render_error(err)

    runs, runs_status = fetch_activities(token, running_only = True)
    if runs_status == 401:
        token, err = get_access_token(api_key, force_refresh = True)
        if err:
            return render_error(err)
        runs, runs_status = fetch_activities(token, running_only = True)

    if runs_status != 200:
        return render_error("API ERR %d" % runs_status)

    last_act = runs[0] if len(runs) > 0 else None
    if include_all_last:
        any_acts, any_status = fetch_activities(token, running_only = False, limit = 1)
        if any_status == 200 and len(any_acts) > 0:
            last_act = any_acts[0]

    summary, _ = fetch_daily_summary(token, today_str)

    data = build_view_data(runs, last_act, summary, week_dates)
    return render_app(data, view_mode, units, goal, today_str, yesterday_str, week_dates, is_demo = False)

# ---------------------------------------------------------------------------
# Garmin Connect Personal API helpers
# ---------------------------------------------------------------------------

def get_access_token(api_key, force_refresh = False):
    cache_key = "garmin_jwt_" + hash.sha256(api_key)[:16]
    if not force_refresh:
        cached = cache.get(cache_key)
        if cached:
            return cached, None

    resp = http.post(
        TOKEN_URL,
        headers = {
            "Authorization": "ApiKey " + api_key,
            "Accept": "*/*",
        },
    )
    if resp.status_code == 401 or resp.status_code == 403:
        return None, "KEY EXPIRED"
    if resp.status_code != 200:
        return None, "AUTH ERR %d" % resp.status_code

    raw_body = resp.body() or ""
    token = raw_body.strip()
    if token.startswith("{"):
        parsed = json.decode(token, default = None)
        if type(parsed) == "dict":
            token = parsed.get("access_token") or parsed.get("token") or ""
        else:
            token = ""
    elif token.startswith('"') and token.endswith('"') and len(token) >= 2:
        token = token[1:-1]

    if type(token) != "string" or not token:
        return None, "NO TOKEN"

    cache.set(cache_key, token, ttl_seconds = TOKEN_TTL)
    return token, None

def fetch_activities(token, running_only = True, limit = 30):
    params = {
        "start": "0",
        "limit": str(limit),
    }
    if running_only:
        params["activityType"] = "running"

    resp = http.get(
        ACTIVITIES_URL,
        params = params,
        headers = {
            "Authorization": "Bearer " + token,
            "Accept": "application/json",
        },
        ttl_seconds = DATA_TTL,
    )
    if resp.status_code != 200:
        return [], resp.status_code

    body = json.decode(resp.body() or "", default = None)
    if type(body) != "list":
        return [], 502
    return body, 200

def fetch_daily_summary(token, date_str):
    resp = http.get(
        SUMMARY_URL,
        params = {"calendarDate": date_str},
        headers = {
            "Authorization": "Bearer " + token,
            "Accept": "application/json",
        },
        ttl_seconds = DATA_TTL,
    )
    if resp.status_code != 200:
        return {}, resp.status_code

    body = json.decode(resp.body() or "", default = None)
    if type(body) != "dict":
        return {}, 502
    return body, 200

# ---------------------------------------------------------------------------
# Data aggregation
# ---------------------------------------------------------------------------

def resolve_timezone(config):
    loc_raw = config.get("location")
    if loc_raw:
        loc = json.decode(loc_raw, default = None)
        if type(loc) == "dict":
            loc_tz = loc.get("timezone")
            if type(loc_tz) == "string" and loc_tz and time.is_valid_timezone(loc_tz):
                return loc_tz

    for candidate in (config.get("timezone"), config.get("$tz")):
        if type(candidate) == "string" and candidate and time.is_valid_timezone(candidate):
            return candidate

    return DEFAULT_TIMEZONE

def get_week_dates(now, utc_noon, week_start):
    weekday_map = WEEKDAYS_SUN if week_start == "sunday" else WEEKDAYS_MON
    day_idx = weekday_map.get(now.format("Mon"), 0)
    monday_or_sun = utc_noon - time.parse_duration("%dh" % (day_idx * 24))
    dates = []
    for i in range(7):
        d = monday_or_sun + time.parse_duration("%dh" % (i * 24))
        dates.append(d.format("2006-01-02"))
    return dates

def build_view_data(runs, last_act, summary, week_dates):
    week_start_str = week_dates[0]
    week_end_str = week_dates[6]

    day_meters = {}
    for d in week_dates:
        day_meters[d] = 0.0

    week_meters = 0.0
    week_seconds = 0.0
    week_count = 0

    for r in runs:
        if type(r) != "dict":
            continue
        start_local = r.get("startTimeLocal") or ""
        act_date = start_local[:10]
        if act_date >= week_start_str and act_date <= week_end_str:
            dist = float(r.get("distance") or 0.0)
            dur = float(r.get("duration") or 0.0)
            week_meters += dist
            week_seconds += dur
            week_count += 1
            if act_date in day_meters:
                day_meters[act_date] = day_meters[act_date] + dist

    daily_bars = [day_meters[d] for d in week_dates]

    last_info = None
    if type(last_act) == "dict":
        act_type_obj = last_act.get("activityType")
        act_type = act_type_obj.get("typeKey") if type(act_type_obj) == "dict" else "running"
        act_type = act_type or "running"
        last_info = {
            "name": last_act.get("activityName") or "Run",
            "date": (last_act.get("startTimeLocal") or "")[:10],
            "type": act_type,
            "meters": float(last_act.get("distance") or 0.0),
            "seconds": float(last_act.get("duration") or 0.0),
            "speed": float(last_act.get("averageSpeed") or 0.0),
            "avg_hr": int(last_act.get("averageHR") or 0),
            "calories": int(last_act.get("calories") or 0),
        }

    bb_cur = summary.get("bodyBatteryMostRecentValue")
    if bb_cur == None:
        bb_cur = summary.get("bodyBatteryAtWakeTime")
    if bb_cur == None:
        bb_cur = summary.get("bodyBatteryHighestValue")

    bb_info = {
        "current": int(bb_cur) if bb_cur != None else None,
        "high": int(summary.get("bodyBatteryHighestValue")) if summary.get("bodyBatteryHighestValue") != None else None,
        "low": int(summary.get("bodyBatteryLowestValue")) if summary.get("bodyBatteryLowestValue") != None else None,
        "charged": int(summary.get("bodyBatteryChargedValue")) if summary.get("bodyBatteryChargedValue") != None else None,
        "drained": int(summary.get("bodyBatteryDrainedValue")) if summary.get("bodyBatteryDrainedValue") != None else None,
        "rhr": int(summary.get("restingHeartRate")) if summary.get("restingHeartRate") != None else None,
    }

    return {
        "week_meters": week_meters,
        "week_seconds": week_seconds,
        "week_count": week_count,
        "daily_bars": daily_bars,
        "last": last_info,
        "bb": bb_info,
    }

def get_demo_data(today_str):
    return {
        "week_meters": 42165.0,  # ~26.2 mi
        "week_seconds": 12420.0,
        "week_count": 5,
        "daily_bars": [0.0, 9538.0, 0.0, 11277.0, 0.0, 21350.0, 0.0],
        "last": {
            "name": "Morning Run",
            "date": today_str,
            "type": "running",
            "meters": 10058.0,  # 6.25 mi
            "seconds": 2985.0,
            "speed": 3.37,
            "avg_hr": 146,
            "calories": 642,
        },
        "bb": {
            "current": 74,
            "high": 92,
            "low": 34,
            "charged": 58,
            "drained": 18,
            "rhr": 47,
        },
    }

# ---------------------------------------------------------------------------
# Rendering
# ---------------------------------------------------------------------------

def render_app(data, view_mode, units, goal, today_str, yesterday_str, week_dates, is_demo = False):
    if view_mode == "weekly":
        return render.Root(child = render_weekly(data, units, goal, today_str, week_dates, is_demo))
    if view_mode == "last_run":
        return render.Root(child = render_last_run(data, units, today_str, yesterday_str, is_demo))
    if view_mode == "body_battery":
        return render.Root(child = render_body_battery(data, is_demo))
    if view_mode == "summary":
        return render.Root(child = render_summary(data, units, goal))

    # Default: Cycle All (~4s per view = 12s total)
    slide_weekly = render_weekly(data, units, goal, today_str, week_dates, is_demo)
    slide_last = render_last_run(data, units, today_str, yesterday_str, is_demo)
    slide_bb = render_body_battery(data, is_demo)

    frames = []
    for _ in range(8):
        frames.append(slide_weekly)
    for _ in range(8):
        frames.append(slide_last)
    for _ in range(8):
        frames.append(slide_bb)

    return render.Root(
        delay = 500,
        child = render.Animation(children = frames),
    )

def render_weekly(data, units, goal, today_str, week_dates, is_demo = False):
    dist = meters_to_units(data["week_meters"], units)
    dist_str = format_dist(dist)
    unit_lbl = units
    count = data["week_count"]
    run_lbl = "%d RUN" % count if count == 1 else "%d RUNS" % count
    header_right = "DEMO" if is_demo else run_lbl

    # Choose distance font so 3+ digit totals never clip
    dist_font = "6x13" if len(dist_str) <= 4 else "5x8"

    # 7-day mini bar chart (27px wide x 12px tall)
    bars = data["daily_bars"]
    max_m = 1.0
    for m in bars:
        if m > max_m:
            max_m = m

    bar_widgets = []
    for i in range(7):
        m = bars[i]
        is_today = week_dates[i] == today_str
        if m > 0:
            h = int((m / max_m) * 9.0 + 0.5)
            if h < 2:
                h = 2
            bar_color = C_GREEN if is_today else C_BLUE
        else:
            h = 1
            bar_color = C_LIGHT if is_today else C_TRACK

        bar_widgets.append(
            render.Column(
                main_align = "end",
                children = [
                    render.Box(width = 2, height = 10 - h, color = C_BG),
                    render.Box(width = 2, height = h, color = bar_color),
                ],
            ),
        )
        if i < 6:
            bar_widgets.append(render.Box(width = 1, height = 10, color = C_BG))

    # Bottom row: goal progress bar or weekly time/pace
    if goal > 0:
        pct = int((dist / goal) * 100.0 + 0.5)
        fill_w = int((min_val(dist, goal) / goal) * 60.0 + 0.5)
        if dist > 0 and fill_w < 1:
            fill_w = 1
        bar_col = C_GREEN if dist >= goal else C_BLUE
        dur_txt = format_duration_short(data["week_seconds"])
        max_left = 14 - len(dur_txt)
        if dist >= goal:
            goal_txt = "GOAL %d%%" % pct
            if len(goal_txt) > max_left:
                goal_txt = "%d%%!" % pct
        else:
            goal_num = format_clean_num(goal)
            goal_txt = "%d%%/%s%s" % (pct, goal_num, unit_lbl)
            if len(goal_txt) > max_left:
                goal_txt = "%d%%/%s" % (pct, goal_num)
            if len(goal_txt) > max_left:
                goal_txt = "%d%%" % pct
        bottom_widget = render.Column(
            children = [
                render.Box(width = 60, height = 1, color = C_BG),
                render.Row(
                    children = [
                        render.Box(width = fill_w, height = 2, color = bar_col),
                        render.Box(width = 60 - fill_w, height = 2, color = C_TRACK),
                    ],
                ),
                render.Box(width = 60, height = 2, color = C_BG),
                render.Row(
                    expanded = True,
                    main_align = "space_between",
                    children = [
                        render.Text(goal_txt, font = "tom-thumb", color = C_GREEN if dist >= goal else C_MUTED),
                        render.Text(dur_txt, font = "tom-thumb", color = C_LIGHT),
                    ],
                ),
            ],
        )
    else:
        avg_speed = (data["week_meters"] / data["week_seconds"]) if data["week_seconds"] > 0 else 0.0
        bottom_widget = render.Column(
            children = [
                render.Box(width = 60, height = 1, color = C_TRACK),
                render.Box(width = 60, height = 2, color = C_BG),
                render.Row(
                    expanded = True,
                    main_align = "space_between",
                    children = [
                        render.Text(format_duration_short(data["week_seconds"]), font = "tom-thumb", color = C_LIGHT),
                        render.Text(format_pace(avg_speed, units), font = "tom-thumb", color = C_GREEN),
                    ],
                ),
            ],
        )

    return render.Box(
        width = 64,
        height = 32,
        color = C_BG,
        child = render.Padding(
            pad = (2, 1, 2, 1),
            child = render.Column(
                expanded = True,
                main_align = "space_between",
                children = [
                    # Header
                    render.Row(
                        expanded = True,
                        main_align = "space_between",
                        cross_align = "center",
                        children = [
                            render.Row(
                                cross_align = "center",
                                children = [
                                    garmin_triangle(C_BLUE),
                                    render.Box(width = 2, height = 1),
                                    render.Text("WEEK", font = "tom-thumb", color = C_MUTED),
                                ],
                            ),
                            render.Text(header_right, font = "tom-thumb", color = C_AMBER if is_demo else C_GREEN),
                        ],
                    ),
                    # Hero distance + 7-day chart
                    render.Row(
                        expanded = True,
                        main_align = "space_between",
                        cross_align = "end",
                        children = [
                            render.Row(
                                cross_align = "end",
                                children = [
                                    render.Text(dist_str, font = dist_font, color = C_WHITE),
                                    render.Padding(
                                        pad = (1, 0, 0, 1),
                                        child = render.Text(unit_lbl, font = "tom-thumb", color = C_BLUE),
                                    ),
                                ],
                            ),
                            render.Row(children = bar_widgets),
                        ],
                    ),
                    # Footer
                    bottom_widget,
                ],
            ),
        ),
    )

def render_last_run(data, units, today_str, yesterday_str, is_demo = False):
    last = data["last"]
    if not last:
        return render_message("LAST RUN", "NO RUNS YET", C_MUTED)

    dist = meters_to_units(last["meters"], units)
    dist_str = format_dist(dist)
    dist_font = "6x13" if len(dist_str) <= 4 else "5x8"
    pace_str = format_pace(last["speed"], units)
    dur_str = format_duration_hms(last["seconds"])
    date_lbl = format_rel_date(last["date"], today_str, yesterday_str)
    title_lbl = "LAST RUN" if "run" in last["type"] else "LAST ACT"

    # Bottom metrics: HR + Calories (or elevation)
    left_footer = render.Row(
        cross_align = "center",
        children = [
            heart_icon(C_RED),
            render.Box(width = 2, height = 1),
            render.Text("%d" % last["avg_hr"] if last["avg_hr"] > 0 else "--", font = "tom-thumb", color = C_RED),
        ],
    )
    right_footer = render.Text(
        "%d CAL" % last["calories"] if last["calories"] > 0 else "",
        font = "tom-thumb",
        color = C_MUTED,
    )

    return render.Box(
        width = 64,
        height = 32,
        color = C_BG,
        child = render.Padding(
            pad = (1, 1, 1, 1),
            child = render.Column(
                expanded = True,
                main_align = "space_between",
                children = [
                    # Header
                    render.Row(
                        expanded = True,
                        main_align = "space_between",
                        cross_align = "center",
                        children = [
                            render.Row(
                                cross_align = "center",
                                children = [
                                    garmin_triangle(C_GREEN),
                                    render.Box(width = 1, height = 1),
                                    render.Text(title_lbl, font = "tom-thumb", color = C_MUTED),
                                ],
                            ),
                            render.Text("DEMO" if is_demo else date_lbl, font = "tom-thumb", color = C_AMBER if is_demo else C_BLUE),
                        ],
                    ),
                    # Middle: Big Distance left, Pace + Time stacked right
                    render.Row(
                        expanded = True,
                        main_align = "space_between",
                        cross_align = "center",
                        children = [
                            render.Row(
                                cross_align = "end",
                                children = [
                                    render.Text(dist_str, font = dist_font, color = C_WHITE),
                                    render.Padding(
                                        pad = (1, 0, 0, 1),
                                        child = render.Text(units, font = "tom-thumb", color = C_BLUE),
                                    ),
                                ],
                            ),
                            render.Column(
                                cross_align = "end",
                                children = [
                                    render.Text(pace_str, font = "tom-thumb", color = C_GREEN),
                                    render.Box(width = 1, height = 1),
                                    render.Text(dur_str, font = "tom-thumb", color = C_LIGHT),
                                ],
                            ),
                        ],
                    ),
                    # Divider + Bottom metrics
                    render.Column(
                        children = [
                            render.Box(width = 62, height = 1, color = C_TRACK),
                            render.Box(width = 62, height = 1, color = C_BG),
                            render.Row(
                                expanded = True,
                                main_align = "space_between",
                                cross_align = "center",
                                children = [left_footer, right_footer],
                            ),
                        ],
                    ),
                ],
            ),
        ),
    )

def render_body_battery(data, is_demo = False):
    bb = data["bb"]
    cur = bb["current"]
    if cur == None:
        return render_message("BATTERY", "NO DATA", C_MUTED)

    bb_color = battery_color(cur)
    val_str = "%d" % cur
    val_font = "6x13" if cur < 100 else "5x8"

    # Battery visual gauge (36px wide x 11px tall + 2px terminal nub)
    inner_max = 32
    fill_w = int((clamp(cur, 0, 100) / 100.0) * inner_max + 0.5)
    if cur > 0 and fill_w < 1:
        fill_w = 1

    battery_gauge = render.Row(
        cross_align = "center",
        children = [
            render.Box(
                width = 36,
                height = 11,
                color = C_BORDER,
                child = render.Padding(
                    pad = 1,
                    child = render.Box(
                        width = 34,
                        height = 9,
                        color = C_BG,
                        child = render.Padding(
                            pad = 1,
                            child = render.Row(
                                children = [
                                    render.Box(width = fill_w, height = 7, color = bb_color),
                                    render.Box(width = inner_max - fill_w, height = 7, color = C_TRACK),
                                ],
                            ),
                        ),
                    ),
                ),
            ),
            render.Box(width = 2, height = 5, color = C_BORDER),
        ],
    )

    # Header right: Resting HR if available
    if is_demo:
        hdr_right = render.Text("DEMO", font = "tom-thumb", color = C_AMBER)
    elif bb["rhr"] != None:
        hdr_right = render.Row(
            cross_align = "center",
            children = [
                heart_icon(C_RED),
                render.Box(width = 1, height = 1),
                render.Text("%d" % bb["rhr"], font = "tom-thumb", color = C_RED),
            ],
        )
    else:
        hdr_right = render.Text("TODAY", font = "tom-thumb", color = C_BLUE)

    # Bottom row: +charged -drained   HI xx
    chg_txt = "+%d" % bb["charged"] if bb["charged"] != None else "+--"
    drn_txt = "-%d" % bb["drained"] if bb["drained"] != None else "---"
    hi_txt = "HI %d" % bb["high"] if bb["high"] != None else ""

    return render.Box(
        width = 64,
        height = 32,
        color = C_BG,
        child = render.Padding(
            pad = (1, 1, 1, 1),
            child = render.Column(
                expanded = True,
                main_align = "space_between",
                children = [
                    # Header
                    render.Row(
                        expanded = True,
                        main_align = "space_between",
                        cross_align = "center",
                        children = [
                            render.Row(
                                cross_align = "center",
                                children = [
                                    garmin_triangle(bb_color),
                                    render.Box(width = 2, height = 1),
                                    render.Text("BATTERY", font = "tom-thumb", color = C_MUTED),
                                ],
                            ),
                            hdr_right,
                        ],
                    ),
                    # Middle: Big value + Battery bar
                    render.Row(
                        expanded = True,
                        main_align = "space_between",
                        cross_align = "center",
                        children = [
                            render.Text(val_str, font = val_font, color = bb_color),
                            battery_gauge,
                        ],
                    ),
                    # Bottom: +charged -drained | HI
                    render.Row(
                        expanded = True,
                        main_align = "space_between",
                        children = [
                            render.Row(
                                children = [
                                    render.Text(chg_txt, font = "tom-thumb", color = C_GREEN),
                                    render.Box(width = 3, height = 1),
                                    render.Text(drn_txt, font = "tom-thumb", color = C_AMBER),
                                ],
                            ),
                            render.Text(hi_txt, font = "tom-thumb", color = C_MUTED),
                        ],
                    ),
                ],
            ),
        ),
    )

def render_summary(data, units, goal):
    wk_dist = meters_to_units(data["week_meters"], units)
    wk_str = "%s%s" % (format_dist(wk_dist), units)
    wk_runs = "%dR" % data["week_count"]

    last = data["last"]
    if last:
        l_dist = "%s%s" % (format_dist(meters_to_units(last["meters"], units)), units)
        l_pace = format_pace(last["speed"], units)
        if len(l_dist) + len(l_pace) >= 13 and len(l_pace) > 2:
            l_pace = l_pace[:-2]
    else:
        l_dist = "--"
        l_pace = ""

    bb_cur = data["bb"]["current"]
    bb_col = battery_color(bb_cur if bb_cur != None else 0)
    bb_fill = int((clamp(bb_cur if bb_cur != None else 0, 0, 100) / 100.0) * 24.0 + 0.5)
    bb_str = "%d" % bb_cur if bb_cur != None else "--"

    goal_fill = 0
    if goal > 0:
        goal_fill = int((min_val(wk_dist, goal) / goal) * 62.0 + 0.5)

    return render.Box(
        width = 64,
        height = 32,
        color = C_BG,
        child = render.Padding(
            pad = (1, 1, 1, 1),
            child = render.Column(
                expanded = True,
                main_align = "space_between",
                children = [
                    # Row 1: Weekly total + goal sliver
                    render.Column(
                        children = [
                            render.Row(
                                expanded = True,
                                main_align = "space_between",
                                children = [
                                    render.Row(
                                        children = [
                                            render.Text("WK", font = "tom-thumb", color = C_BLUE),
                                            render.Box(width = 2, height = 1),
                                            render.Text(wk_str, font = "tom-thumb", color = C_WHITE),
                                        ],
                                    ),
                                    render.Text(wk_runs, font = "tom-thumb", color = C_GREEN),
                                ],
                            ),
                            render.Row(
                                children = [
                                    render.Box(width = goal_fill, height = 2, color = C_GREEN if wk_dist >= goal else C_BLUE),
                                    render.Box(width = 62 - goal_fill, height = 2, color = C_TRACK),
                                ],
                            ) if goal > 0 else render.Box(width = 62, height = 1, color = C_TRACK),
                        ],
                    ),
                    # Row 2: Last run
                    render.Row(
                        expanded = True,
                        main_align = "space_between",
                        children = [
                            render.Row(
                                children = [
                                    render.Text("RN", font = "tom-thumb", color = C_MUTED),
                                    render.Box(width = 2, height = 1),
                                    render.Text(l_dist, font = "tom-thumb", color = C_WHITE),
                                ],
                            ),
                            render.Text(l_pace, font = "tom-thumb", color = C_GREEN),
                        ],
                    ),
                    # Row 3: Body Battery
                    render.Row(
                        expanded = True,
                        main_align = "space_between",
                        cross_align = "center",
                        children = [
                            render.Text("BB", font = "tom-thumb", color = C_MUTED),
                            render.Row(
                                cross_align = "center",
                                children = [
                                    render.Box(
                                        width = 26,
                                        height = 5,
                                        color = C_BORDER,
                                        child = render.Padding(
                                            pad = 1,
                                            child = render.Row(
                                                children = [
                                                    render.Box(width = bb_fill, height = 3, color = bb_col),
                                                    render.Box(width = 24 - bb_fill, height = 3, color = C_TRACK),
                                                ],
                                            ),
                                        ),
                                    ),
                                    render.Box(width = 1, height = 3, color = C_BORDER),
                                ],
                            ),
                            render.Text(bb_str, font = "tom-thumb", color = bb_col),
                        ],
                    ),
                ],
            ),
        ),
    )

def render_error(msg):
    return render.Root(child = render_message("GARMIN", msg, C_RED))

def render_message(title, msg, color):
    return render.Box(
        width = 64,
        height = 32,
        color = C_BG,
        child = render.Padding(
            pad = 2,
            child = render.Column(
                expanded = True,
                main_align = "space_evenly",
                cross_align = "center",
                children = [
                    render.Row(
                        main_align = "center",
                        cross_align = "center",
                        children = [
                            garmin_triangle(C_BLUE),
                            render.Box(width = 2, height = 1),
                            render.Text(title, font = "tom-thumb", color = C_MUTED),
                        ],
                    ),
                    render.Text(msg, font = "tom-thumb", color = color),
                ],
            ),
        ),
    )

# ---------------------------------------------------------------------------
# Tiny pixel-art icons (no external assets needed)
# ---------------------------------------------------------------------------

def garmin_triangle(color):
    return render.Column(
        cross_align = "center",
        children = [
            render.Box(width = 1, height = 1, color = color),
            render.Box(width = 3, height = 1, color = color),
            render.Box(width = 5, height = 1, color = color),
            render.Box(width = 5, height = 1, color = color),
        ],
    )

def heart_icon(color):
    return render.Column(
        cross_align = "center",
        children = [
            render.Row(
                children = [
                    render.Box(width = 2, height = 1, color = color),
                    render.Box(width = 1, height = 1, color = C_BG),
                    render.Box(width = 2, height = 1, color = color),
                ],
            ),
            render.Box(width = 5, height = 1, color = color),
            render.Box(width = 3, height = 1, color = color),
            render.Box(width = 1, height = 1, color = color),
        ],
    )

# ---------------------------------------------------------------------------
# Formatting & math utilities
# ---------------------------------------------------------------------------

def battery_color(val):
    if val >= 70:
        return C_GREEN
    if val >= 40:
        return C_BLUE
    if val >= 20:
        return C_AMBER
    return C_RED

def meters_to_units(meters, units):
    if units == "km":
        return meters / 1000.0
    return meters / 1609.344

def format_dist(val):
    if val >= 100.0:
        return "%d" % int(val + 0.5)
    tenths = int(val * 10.0 + 0.5)
    return "%d.%d" % (tenths // 10, tenths % 10)

def format_clean_num(val):
    rounded = int(val + 0.5)
    if abs_val(val - float(rounded)) < 0.05:
        return "%d" % rounded
    return format_dist(val)

def pad2(n):
    return ("0%d" % n) if n < 10 else ("%d" % n)

def format_pace(speed_mps, units):
    if speed_mps <= 0.05:
        return "--:--"
    unit_meters = 1000.0 if units == "km" else 1609.344
    sec_per_unit = int(unit_meters / speed_mps + 0.5)
    mins = sec_per_unit // 60
    secs = sec_per_unit % 60
    suffix = "/k" if units == "km" else "/m"
    if mins > 99:
        return "--:--"
    return "%d:%s%s" % (mins, pad2(secs), suffix)

def format_duration_hms(seconds):
    total = int(seconds + 0.5)
    hrs = total // 3600
    mins = (total % 3600) // 60
    secs = total % 60
    if hrs > 0:
        return "%dh%sm" % (hrs, pad2(mins))
    return "%d:%s" % (mins, pad2(secs))

def format_duration_short(seconds):
    total = int(seconds + 0.5)
    hrs = total // 3600
    mins = (total % 3600) // 60
    if hrs > 0:
        return "%dh%sm" % (hrs, pad2(mins))
    return "%dm" % mins

def format_rel_date(date_str, today_str, yesterday_str):
    if not date_str:
        return ""
    if date_str == today_str:
        return "TODAY"
    if date_str == yesterday_str:
        return "YEST"
    if len(date_str) >= 10:
        mon = MONTHS.get(date_str[5:7], date_str[5:7])
        day = int(date_str[8:10]) if date_str[8:10].isdigit() else date_str[8:10]
        return "%s %s" % (mon, day)
    return date_str

def parse_float(s, default_val):
    s = (s or "").strip()
    if not s:
        return default_val
    parts = s.split(".")
    if len(parts) > 2:
        return default_val
    if not parts[0].isdigit() and parts[0] != "":
        return default_val
    whole = int(parts[0]) if parts[0] else 0
    frac = 0.0
    if len(parts) == 2 and parts[1]:
        if not parts[1].isdigit():
            return default_val
        denom = 1.0
        for _ in range(len(parts[1])):
            denom *= 10.0
        frac = float(int(parts[1])) / denom
    return float(whole) + frac

def clamp(v, lo, hi):
    if v < lo:
        return lo
    if v > hi:
        return hi
    return v

def min_val(a, b):
    return a if a < b else b

def abs_val(v):
    return -v if v < 0 else v

# ---------------------------------------------------------------------------
# Schema
# ---------------------------------------------------------------------------

def get_schema():
    return schema.Schema(
        version = "1",
        fields = [
            schema.Text(
                id = "api_key",
                name = "Garmin Personal API Key",
                desc = "Generate in Garmin Connect Web under Personal API settings.",
                icon = "key",
                secret = True,
            ),
            schema.Dropdown(
                id = "view_mode",
                name = "Display Mode",
                desc = "Choose which stats to show on the display.",
                icon = "display",
                default = "cycle",
                options = [
                    schema.Option(display = "Cycle All (Weekly, Run, Battery)", value = "cycle"),
                    schema.Option(display = "Weekly Running Total", value = "weekly"),
                    schema.Option(display = "Last Run", value = "last_run"),
                    schema.Option(display = "Body Battery", value = "body_battery"),
                    schema.Option(display = "Compact All-in-One", value = "summary"),
                ],
            ),
            schema.Dropdown(
                id = "units",
                name = "Distance Units",
                desc = "Miles or kilometers.",
                icon = "ruler",
                default = "mi",
                options = [
                    schema.Option(display = "Miles (mi)", value = "mi"),
                    schema.Option(display = "Kilometers (km)", value = "km"),
                ],
            ),
            schema.Text(
                id = "weekly_goal",
                name = "Weekly Distance Goal",
                desc = "Target weekly distance in selected units (0 to hide bar).",
                icon = "bullseye",
                default = "30",
            ),
            schema.Dropdown(
                id = "week_start",
                name = "Week Starts On",
                desc = "First day of the running week.",
                icon = "calendar",
                default = "monday",
                options = [
                    schema.Option(display = "Monday", value = "monday"),
                    schema.Option(display = "Sunday", value = "sunday"),
                ],
            ),
            schema.Toggle(
                id = "all_activities_last",
                name = "Any Activity for Last Activity",
                desc = "Show your latest activity of any type instead of only runs.",
                icon = "personRunning",
                default = False,
            ),
            schema.Location(
                id = "location",
                name = "Location",
                desc = "Location for your local timezone (today and week boundaries).",
                icon = "locationDot",
            ),
        ],
    )
