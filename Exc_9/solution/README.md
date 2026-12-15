# Exercise 9: The dashboard, on demand

**Result:** with an indexed `logs` table for the crash report and a rollup table for the error rate, every
requirement is met: **fast · scales · fresh · correct · new questions answered** (output in section 3).

## 0. Starting point: what the example does

The example (raw records in `logs`, no index) meets fresh, correct and new questions, but **not fast and not
scales**:

| Requirement | Limit | Crash report | Error rate | Result |
|---|---|---|---|---|
| **Fast** (p95, 50 screens refreshing) | ≤ 100 ms | 5,000 ms | 5,000 ms | NOT MET |
| Fast (one query alone) | – | 671 ms | 20 ms | – |
| Answers failed or > 5 s | – | 72 of 81 | 55 of 81 | – |
| **Scales** (records touched per query) | ≤ 1,000,000 | 2,039,997 | 2,000,000 | NOT MET |
| **Fresh** (p95 delay) | ≤ 5 s | – | 0.1 s | MET |
| **Correct** (rows right) | ≥ 99 % | 150 of 150 (100 %) | 15 of 15 (100 %) | MET |
| **New questions** | ≤ 5 s | 5 ms / 474 ms | | MET |

- **Fast:** the crash report alone takes 671 ms. The screens ask for it 10 times per second, so Pinot would
  need about 10 × 0.671 s ≈ 6.7 s of CPU work per second, but it has only 2 cores (2 s of work per second).
  The queries pile up, the answers take over 5 s, and `check_all` stopped the screens after 8 of 45 s. The
  error rate alone is fast (20 ms), but it waits in the same queue on the same 2 cores, so it fails too.
- **Scales:** both panels touch about 2 million records per query, the whole log: every new record makes
  every query more expensive.
- **Met:** Pinot computes each answer from the raw records when it is asked, so a new or late record simply
  counts at the next query, and any new question can be asked on `logs`.

**Finding or counting? (SCALES)**

| | Crash report | Error rate |
|---|---|---|
| values scanned to **find** the rows | 2,033,343 | 0 |
| records read (rows found) | 6,654 | 2,000,000 |
| values read to **count** them | 13,308 | 4,000,000 |
| rows in the result | 150 | 15 |

- **Crash report = a finding problem:** a regex on the `content` of ~2 million records to find only 6,654
  rows (≈ 0.3 %). Counting those few rows is cheap.
- **Error rate = a counting problem:** no `WHERE`, so nothing to find, but it reads every record
  (2,000,000 records × 2 columns = 4,000,000 values) to produce 15 rows.

The two panels have different problems, so they get different features.

## 1. My design

| Panel | Its work is mostly | Where it happens | Pinot features |
|---|---|---|---|
| **Crash report** | finding | **query time**, in `logs` (raw records), but the rows are found by indexes, not by a scan | text index on `content` (`TEXT_MATCH`), inverted index on `severity` |
| **Error rate** | counting | **write time**, in a second table `logs_rollup` | rollup table (ingestion transform + aggregation) |

```python
# logs: the raw records, with indexes to FIND rows (crash report)
schema = copy.deepcopy(SCHEMA)
logs = realtime_table(schema)
logs["tableIndexConfig"].update(INVERTED_INDEX)   # severity, status, user_id: value -> rows
logs["tableIndexConfig"].update(RAW_CONTENT)      # content stored as it is (no dictionary)
logs["fieldConfigList"] = TEXT_INDEX              # content: word -> rows

# logs_rollup: counts added up at write time (error rate)
rollup_schema = copy.deepcopy(ROLLUP_SCHEMA)
rollup = realtime_table(rollup_schema, "interval_start")
rollup["ingestionConfig"] = ROLLUP_INGESTION
rollup["tableIndexConfig"]["noDictionaryColumns"] = ["records"]

TABLES = [(schema, logs), (rollup_schema, rollup)]
```

```sql
-- CRASH_REPORT
SELECT FLOOR("timestamp" / 10000) * 10000 AS interval_start, user_id, COUNT(*) AS crash_count
FROM logs
WHERE TEXT_MATCH(content, 'crash') AND severity IN ('High', 'Critical')
GROUP BY interval_start, user_id
HAVING COUNT(*) > 2
LIMIT 100000

-- ERROR_RATE
SELECT interval_start, status, SUM(records) AS record_count
FROM logs_rollup
GROUP BY interval_start, status
LIMIT 100000
```

### Crash report: indexes, work at query time

Its expensive part was **finding** the rows: a regex over every `content` value. An index moves exactly this
work: the **text index** keeps, for each word, the rows that contain it, so `TEXT_MATCH(content, 'crash')`
looks the word up instead of reading 2 million sentences. The **inverted index** does the same for
`severity IN ('High', 'Critical')`, and Pinot intersects the two row lists. What is left, counting the
~10,000 rows found per interval and user, is cheap, so precomputing it would gain little.

Result: **0 values scanned to find the rows** (instead of 2,033,343), 10,685 records touched per query,
p95 18 ms under load.

The work stays at query time on the raw records, so the panel keeps everything the pull model gives for
free: a late record counts at the next query, and the query can be changed at any time.

### Error rate: rollup table, work at write time

An index cannot help here: it **finds** rows, but the error rate has no filter and must **count** every
record. Precomputing pays when many rows become few: per 10-second interval about 200,000 records become
3 rows (one per status). So the counting is moved to **write time**: `logs_rollup` reads the same topic and
stores one row per `interval_start`, `status` and `crash_user` with the number of records it stands for
(`records`). The panel just adds these counts up with `SUM(records)`.

Result: `logs_rollup` holds **13,977 rows for 2,240,000 records** (≈ 160 × fewer). The panel touches
10,134 rows per query instead of 2,000,000 records, p95 10 ms under load. A late record is simply one more
row (or a higher count) in its interval, and `SUM` adds it at the next query.

### An alternative I rejected: a star-tree index in `logs` for the error rate

The star-tree index (design B of the hints: `interval_start` and `severe_crash` as ingestion transforms,
`STAR_TREE` on `logs`) also adds up counts at write time and would keep everything in one table. I rejected
it with an argument (not measured): the star-tree is **built only when a segment is sealed**. The newest
records sit in the 4 consuming segments (up to 100,000 records each), which are still read **record by
record**. So each query would still touch up to ~400,000 raw records, and how many depends on when the last
segment was sealed. The rollup table aggregates **as the records arrive**, in the consuming segment too, so
its cost stays small all the time. The star-tree would also add two columns to `logs` whose rules are fixed
at ingestion.

(A second rejected idea: an inverted index for the error rate. It would not help, because an index finds
rows but does not count them, and the error rate has no filter.)

### What it costs

| Table | Stores | Cost |
|---|---|---|
| `logs` | all 2,240,000 raw records + a text index (Lucene, one per segment) + inverted indexes on `severity`, `status`, `user_id` | 230 MB of sealed segments (less than the example's 428 MB: `content` is stored raw instead of in a dictionary of almost unique sentences); extra work at ingestion to keep the indexes up to date |
| `logs_rollup` | 13,977 rows: interval, status, crash user, count, **no raw records** | small, but Pinot reads the topic **twice**; its rules (`interval_start`, `crash_user`) are fixed when a record is read |

**A new panel next month, e.g. crashes of *any* severity:**

- **Nothing to change in a table.** The crash report runs on the raw records in `logs`, so the new panel is
  just a new query: drop the severity filter.

  ```sql
  SELECT FLOOR("timestamp" / 10000) * 10000 AS interval_start, user_id, COUNT(*) AS crash_count
  FROM logs
  WHERE TEXT_MATCH(content, 'crash')
  GROUP BY interval_start, user_id
  HAVING COUNT(*) > 2
  LIMIT 100000
  ```

  It is fast at once (the text index finds the rows) and correct for **all** records, old ones included.
- **If it were built on the rollup table instead**, I would have to change the `crash_user` rule, create the
  table again and let Pinot read the whole topic again, because records already read keep the old rule. This
  is why the crash report stays on the raw records: the rollup table is only for the one question it was built
  for, the error rate.
- The price of the index design: if the panel has to **count** many rows (e.g. "all records per user and
  interval"), indexes do not help, and it would need its own rollup.

## 2. Inside Pinot

### How much less work: the crash report

The crash report is the panel that gained most in time (671 ms → 12–27 ms alone).

![Query stats](ui-stats.png)

| | Example (`REGEXP_LIKE`, no index; numbers from `check_all`) | My design (`TEXT_MATCH` + indexes; Query Console) |
|---|---|---|
| time for one query (`timeUsedMs`) | 671 ms | **12 ms** |
| values scanned to find the rows (`numEntriesScannedInFilter`) | **2,033,343** | **0** |
| records read (`numDocsScanned`) | 6,654 | 14,716 |
| values read to count (`numEntriesScannedPostFilter`) | 13,308 | 29,432 (2 columns × 14,716) |
| records touched in total | 2,039,997 | **14,716** (≈ 140 × fewer) |

My design reads a few more records because the log has grown (2,240,000 records, including the live records
of both checks, every 10th of them mentions a crash). It still touches about 140 times fewer records, and the
work no longer grows with the size of the log: it grows only with the number of severe crashes.

### The plan: which operator does the work

![Query plan, part 1](ui-plan.png)
![Query plan, part 2](ui-plan-2.png)

Read from the bottom up:

| Operator | What it does |
|---|---|
| `FILTER_TEXT_INDEX` (`text_match(content,'crash')`) | **finds** the rows that mention a crash in the text index |
| `FILTER_INVERTED_INDEX` (`severity IN ('High','Critical')`) | **finds** the severe rows in the inverted index |
| `FILTER_AND` | intersects the two row lists: the severe crashes |
| `DOC_ID_SET` → `PROJECT(user_id, timestamp)` | reads only 2 columns, only for the rows found |
| `TRANSFORM` → `GROUP_BY` | computes the interval start and **counts** per interval and user |
| `COMBINE_GROUP_BY` → `BROKER_REDUCE(havingFilter: count(*) > 2)` | merges the 25 segments and keeps the users with more than 2 crashes |

The saving comes from `FILTER_TEXT_INDEX` and `FILTER_INVERTED_INDEX`: in the example, the filter was a
full scan that ran the regex on every `content` value (2,033,343 values). Now the indexes find the rows and
**no value is scanned** in the filter.

### Where Pinot remembers how far it has read the topic

![Segment metadata](ui-segment.png)

The sealed segment `logs__0__0__...` holds `segment.realtime.startOffset` **0** to `endOffset` **100000** of
partition 0 (`segment.total.docs` 100000, status `DONE`). Every sealed segment stores the Kafka offset range of
the records it holds (output of `segments("logs")`: partition 0 holds 0-100,000, 100,000-200,000, ... with no
gaps or overlaps).

So Pinot remembers its position **in its own data**: it uses no consumer group and commits nothing to Kafka.
After a restart it continues after the `endOffset` of the last sealed segment and reads the consuming part
again. This is **architecture B of Exercise 7, "the lake is the truth"**: there, the next offset was the
highest `kafka_offset` in the lake + 1, so data and position could never disagree. In Pinot, the segment and
its offsets are written together, so they cannot disagree either.

(Something I ran into: Kafka is not a permanent store. The topic deletes records after 7 days by default:
after a break, the earliest offsets of `logs` were ~500,000 per partition and Pinot read only the live
records. I had to create the topic and run the generator again. Pinot keeps the records in its segments, Kafka
does not.)

### Late records without a watermark, and what that costs

A late record is just one more row: it lands in the consuming segment of `logs` (and as a row or a higher count
in `logs_rollup`) with its old `timestamp`, and the **next query** counts it in its interval, because every
query computes the panel from all records Pinot has at that moment. Nothing is finalized in advance, so
nothing has to wait (CORRECT: 100 % with 6,018 late records, up to 30 s late).

What it costs compared with Exercise 8:

- **The work is repeated on every refresh.** Exercise 8 counted each record once, when it arrived; Pinot
  computes the panel again for every query (10 times per second). That is why the example was too slow, and
  why my design needs indexes and a rollup to make each query cheap.
- **No interval is ever final.** An answer can still change when a late record arrives, so there is no
  moment to push an alert "this interval is complete", as the stream of Exercise 8 did with its watermark.
- **Pinot has to keep the data** (raw records in `logs`, counts in `logs_rollup`) to answer later queries,
  whereas the stream only kept its state until the watermark passed.
- In return, there is **no waiting and nothing dropped**: Exercise 8 published an interval only after the
  watermark, and records later than the watermark were lost.

## 3. Output of `check_all`

### My design

```
tables logs, logs_rollup created; Pinot reads the topic `logs` (2,120,000 records) into them
  ...   0 s  records read: logs: starting, logs_rollup: starting
  ...  15 s  records read: logs: 832,636, logs_rollup: 2,120,000
  ... all of the topic read after 31 s
   34 s  writing 2,000 live records/s into `logs` for 60 s; from 5 s on, 50 screens refresh the dashboard every 5 s (10 refreshes/s, both panels)
   84 s  450 dashboard refreshes done; waiting for the last answers
   94 s  120,000 live records written (6,018 late); waiting until Pinot has read them

THE CHECK: Pinot read the topic (2,120,000 records before the check) into logs, logs_rollup in 31 s;
           then 120,000 live records in 60 s, 6,018 of them late (by up to 30 s),
           while 50 screens refreshed the dashboard every 5 s (10 refreshes/s, both panels).
THE TRUTH: counted over every live record written, late ones included, in 5 complete 10-second intervals:
           134 problems (crash report) and 15 rows (error rate).

FAST: each panel answers in at most 100 ms (p95), at 10 refreshes/s
  crash report: time per answer, 50 screens refreshing      p50 11 ms · p95 18 ms             MET
    time per answer alone (one query, nothing else running) 27 ms
  error rate: time per answer, 50 screens refreshing        p50 4 ms · p95 10 ms              MET
    time per answer alone (one query, nothing else running) 3 ms

SCALES: each panel touches at most 1,000,000 records per query (scanned to find the rows + read),
        so that it stays fast when the log grows
  crash report: records touched per query                   10,685                            MET
    values scanned to find the rows (filter)                0
    records read (the rows found)                           10,685
    values read to count them (aggregate)                   21,370
  error rate: records touched per query                     10,134                            MET
    values scanned to find the rows (filter)                0
    records read (the rows found)                           10,134
    values read to count them (aggregate)                   30,402

FRESH: a record counts on the dashboard at most 5 s after it was written (p95)
  delay until a live record counts (error rate)             p50 0.1 s · p95 0.1 s             MET

CORRECT: at least 99 % of the rows of each panel right, late records included
  crash report: rows right                                  134 of 134 (100.0 %)              MET
  error rate: rows right                                    15 of 15 (100.0 %)                MET

NEW QUESTIONS: answered from the table `logs` within 5 s, without changing any table
  what happened to one user? (their last 20 failures)       2 ms                              MET
  which IP addresses caused the most vulnerability alerts?  160 ms                            MET

COST: what the tables store
  logs: rows                                                2,240,000
  logs: size of its sealed segments                         230 MB
  logs_rollup: rows                                         13,977
  logs_rollup: size of its sealed segments                  none sealed yet

RESULT: fast · scales · fresh · correct · new questions answered
```

### Example (raw records, no index)

```
tables logs created; Pinot reads the topic `logs` (2,000,000 records) into them
  ...   0 s  records read: logs: 0
  ... all of the topic read after 18 s
   27 s  writing 2,000 live records/s into `logs` for 60 s; from 5 s on, 50 screens refresh the dashboard every 5 s (10 refreshes/s, both panels)
   40 s  the dashboard cannot keep up (queries pile up): load stopped after 8 s; waiting for the queries still running
   87 s  120,000 live records written (6,018 late); waiting until Pinot has read them

THE CHECK: Pinot read the topic (2,000,000 records before the check) into logs in 18 s;
           then 120,000 live records in 60 s, 6,018 of them late (by up to 30 s),
           while 50 screens refreshed the dashboard every 5 s (10 refreshes/s, both panels).
THE TRUTH: counted over every live record written, late ones included, in 5 complete 10-second intervals:
           150 problems (crash report) and 15 rows (error rate).

FAST: each panel answers in at most 100 ms (p95), at 10 refreshes/s
  crash report: time per answer, 50 screens refreshing      p50 5,000 ms · p95 5,000 ms       NOT MET
    time per answer alone (one query, nothing else running) 671 ms
    answers that failed or took over 5 s                    72 of 81
  error rate: time per answer, 50 screens refreshing        p50 5,000 ms · p95 5,000 ms       NOT MET
    time per answer alone (one query, nothing else running) 20 ms
    answers that failed or took over 5 s                    55 of 81
    the screens stopped after 8 s of 45 s                   queries piled up

SCALES: each panel touches at most 1,000,000 records per query (scanned to find the rows + read),
        so that it stays fast when the log grows
  crash report: records touched per query                   2,039,997                         NOT MET
    values scanned to find the rows (filter)                2,033,343
    records read (the rows found)                           6,654
    values read to count them (aggregate)                   13,308
  error rate: records touched per query                     2,000,000                         NOT MET
    values scanned to find the rows (filter)                0
    records read (the rows found)                           2,000,000
    values read to count them (aggregate)                   4,000,000

FRESH: a record counts on the dashboard at most 5 s after it was written (p95)
  delay until a live record counts (error rate)             p50 0.0 s · p95 0.1 s             MET

CORRECT: at least 99 % of the rows of each panel right, late records included
  crash report: rows right                                  150 of 150 (100.0 %)              MET
  error rate: rows right                                    15 of 15 (100.0 %)                MET

NEW QUESTIONS: answered from the table `logs` within 5 s, without changing any table
  what happened to one user? (their last 20 failures)       5 ms                              MET
  which IP addresses caused the most vulnerability alerts?  474 ms                            MET

COST: what the tables store
  logs: rows                                                2,120,000
  logs: size of its sealed segments                         428 MB

RESULT: NOT fast · NOT scales · fresh · correct · new questions answered
```
