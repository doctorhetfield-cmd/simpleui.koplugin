# Reading Stats & Streaks

## Reading Stats module

A grid of cards that you compose yourself. Pick the stats you want, grouped into:

- **Time** — today, week, month, year, daily average, all time.
- **Pages**.
- **Books** — finished, in progress, not started, abandoned.
- **Habits** — streak, peak reading hour, most-read weekday, sessions, longest and average session, pages per hour.

You can add several instances of the module, each with its own selection.

### Display styles

- **Cards** — compact number cards.
- **Detailed Cards** — adds charts: bars for the week and year, a heatmap, hour-of-day and weekday shares, and streak dots. When a card is too narrow for its chart it falls back to text. A row is as tall as its tallest card, and in a taller bento row the extra space is shared out between the rows of cards.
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

Annual, monthly and daily goals are set from the Reading Goals module settings. Books read on paper can be added by hand, either one at a time or as a count for a given year.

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
