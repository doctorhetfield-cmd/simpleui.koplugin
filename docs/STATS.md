# Reading Stats & Streaks

## Reading Stats module

A grid of cards that you compose yourself. Pick the stats you want, grouped into:

- **Time** — today, week, month, year, daily average, all time.
- **Pages**.
- **Books** — finished (all time and this year), the year projection and the book you read the most around this date a year ago.
- **Library** — books in the library, the share finished, authors, series, and the books in progress, not started and abandoned. Authors and series only count books with metadata (CoverBrowser or Calibre). Tapping a card opens the home, authors or series view.
- **Goals** — the annual goal with its pace (books ahead of or behind where the date calls for), and the monthly and daily reading time goals with the time to go. Tap a goal card to set or change the goal. A daily pages goal and a weekly reading days goal complete the set.
- **Habits** — streak, longest streak, consistency (share of the last 14 days with reading), peak reading hour, most-read weekday, sessions, longest and average session, pages per hour.

You can add several instances of the module, each with its own selection.

### Display styles

- **Cards** — compact number cards.
- **Detailed Cards** — adds charts: bars for the week, the year, the books finished per month and the last 14 days, a heatmap, hour-of-day and weekday shares, and streak dots. Goal cards show a progress bar with a tick at the amount expected by now. When a card is too narrow for its chart it falls back to text. A row is as tall as its tallest card, and in a taller bento row the extra space is shared out between the rows of cards.
- **List** — one line per stat.

### Card width and position

Each card spans a number of columns (1/3, 1/2, 2/3 or the full row). Tap a card to open its action sheet:

- the page the card opens (finished books, streak manager or Reading Insights);
- **Edit card**: width, position within the grid (← → swaps with the previous or next card) and **Highlight card**.

A highlighted card is drawn with a solid background in the module's **Highlight color** (black, gray, accent or secondary). Highlighting is available in Cards and Detailed styles.

## Statistics windows

- **Reading Insights** — a stack of categories: Today, Day streak, Week streak, This week, This month, When you read, All time, By year and Books and pages. Charts compare this week with the previous one, show reading per day of the month, an activity calendar, when in the day and week you read, and the books finished and pages read month by month. Books and pages has its own year picker, which also lists the years books were finished in.
- **Streak Manager** — a month calendar of your reading activity, followed by Last N days, Day streak, Week streak and Freezes. Freezes work like this: you bank freezes automatically as you read, then spend one to cover a single missed day right after an active one, so a one-off gap does not reset your streak.
- **Reading Heatmap** — the full-screen calendar and time-of-day grids; page back through earlier blocks.
- **Finished Books** — every book you finished this year, with the date range you spent reading each one.

## Reading goals

The annual, monthly, daily, daily pages and weekly reading days goals are shared by the Reading Goals module and the goal cards of the Reading Stats module. Set them from either module's settings, from the Stats menu or by tapping a goal row or card. In the Reading Goals module the daily pages and weekly reading days goals are hidden until you turn them on. Books read on paper can be added by hand, either one at a time or as a count for a given year.

## Where each figure comes from

Every screen that shows a statistic reads it from one of these sources, so the home screen, Reading Insights, the Streak Manager and the book windows always agree.

| Figure | Source |
| --- | --- |
| Daily history: time, pages, page turns and active days per day, week, month and year; streaks; heatmap days; Reading Insights totals; pages per month | `infra/stats/sui_stats_ledger.lua` (`Ledger.get`, `Snapshot`). Period totals come from `SP.periodTotals`; streak walks from `infra/stats/sui_stats_streak.lua`. |
| Finished books, goals, books per month, books finished in the last 30 days (year projection) | `infra/stats/sui_stats_finished.lua` (`Finished.getFinishedBooks`, `Finished.countFinished`, `Finished.countFinishedBooks`). The projection itself is `modules/reading_stats/sui_projection.lua`. |
| Goal cards: pace and time left | `infra/stats/sui_stats_goal_pace.lua`, over `Goals.get` and the totals of the ledger. |
| A year ago | `SP.getYearAgo` (one query on `page_stat_data` for the week around today's date a year back; the window is `infra/stats/sui_stats_year_ago.lua`). |
| Library counts | `features/library/sui_library_counts.lua` (`FacetGroups`) and `SP.getStatusCounts`. |
| Per-book figures: days, time, pages read, time per page, book detail | `infra/stats/sui_stats_book.lua` (`BookStats.fetch`, `BookStats.fetchDetail`), capped by KOReader's statistics "max time per page". |
| Reading sessions | `SP.getSessionRecords` (row-level query). |
| Weekday × hour | `infra/stats/sui_stats_heatmap.lua` (row-level query). |
| Database access | Only `Config.openStatsDB()`. |

A new figure is taken from these sources. A new query on the statistics database is added only for row-level data the daily ledger does not hold, inside the file that owns that figure. `scripts/tests/stats_sources_spec.lua` checks that no other file queries or opens the database.

`scripts/tests/e2e/run.sh stats` checks the figures end to end in the KOReader emulator: it builds a statistics database with known reading, opens the Home Screen and every statistics window through their real entry points, and compares what each screen shows with the database and with the other screens.

## Technical note

Simple UI keeps a small change-tracking table and three triggers in KOReader's statistics database, so the home screen can update after a reading session without rescanning your whole history.

To remove them, drop the triggers before (or together with) the table:

```sql
DROP TRIGGER IF EXISTS simpleui_stats_ins;
DROP TRIGGER IF EXISTS simpleui_stats_del;
DROP TRIGGER IF EXISTS simpleui_stats_upd;
DROP TABLE IF EXISTS simpleui_stats_meta;
```

Back to the [README](../README.md).
