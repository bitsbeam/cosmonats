# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- `Cosmo::Chain`, included alongside `Cosmo::Job`, lets a job's `perform` record chains, `chain [A, id], [B, id]` or `chain.link(A, id).link(B, id)`, whose links run one after another, each once every job of the link before it, fan-outs included, has finished
- `Cosmo::Workflow`, included alongside `Cosmo::Job`, lets a job's `perform` record workflows, `workflow { |w| w.node :b, B, id, after: :a }`, whose nodes each start once the nodes they run after are done, so independent branches run side by side; a chain is now a workflow whose links each run after the one before
- `Cosmo::Continuable`, included alongside `Cosmo::Job`, splits a job's `perform` into steps with cursors: while its worker stops or is quiet, the job stops at a checkpoint and resumes where it stopped, as the same job; failures add up over the whole job and `resumptions:` (default 100) caps how often it resumes
- A `Cosmo::Continuable` step can wait without holding a worker thread: `step :name, in:` or `at:` waits for a time, `await :name, timeout:` waits for a signal sent with `Cosmo::Continuable.signal(jid, :name, **data)`, and `fan_out` inside a step waits for the jobs it enqueued; `ctx` keeps values between steps and `halt!` ends the job early
- `config.waits` limits waiting jobs: an `await` without `timeout:` returns `:timeout` after `max_wait`, and a signal no job reads is deleted after `signal_ttl` (both 30 days by default)
- The web UI's Jobs page has a Waiting tab listing waiting jobs, with what each waits for, and buttons to send the awaited signal, resume now or cancel
- The ActiveJob adapter answers Rails' `stopping?`, so Rails 8.1 continuations stop and resume on Cosmo workers, and `Engine#stopping?` tells whether this process's worker is stopping
- `Job#fan_out` enqueues jobs in a batch nested in the job's own batch, so that batch waits for them too
- `Batch#hold` and `Batch#release` keep a batch open with no job in it, and `Batch.find` gets a batch by id
- The web UI gives each batch its own page: a breadcrumb up to the top batch, and its nested batches, paginated, or a chain's links or a workflow's nodes with their state

### Changed

- A nested batch's id is its parent's id, a dot and its own id (`import.rows`); an own id given with `parent:` can't hold a dot

### Fixed

- A retried job that creates its nested batch again (`Batch.new(bid:, parent:)`) no longer links it to the parent twice, which left the parent open forever

## [0.11.0] - 2026-12-16

### Added

- The web UI's batches show how long a finished batch took; the finalized snapshot, and so the callbacks' `stats`, now carries `finished_at`
- `Batch#jobs(retriable: true)` keeps the batch open while its block is re-run, such as by a retried job after its worker died, so the batch neither finishes early nor hangs
- `set(jid:)`, and `set(jids:)` or `perform_bulk(jids:)` for a bulk, fix a job's id instead of generating one, so enqueueing it again within the stream's `duplicate_window` is a no-op, and a batch counts it once
- `Cosmo::Batch.new(description:)` takes free text, optionally with links (`a`, `b`, `i`, `em`, `strong`, `code`, `br`; other HTML is escaped), shown on the web UI's batch cards and table rows
- `lanes: N` on a job consumer splits its stream between N consumers polled in turn, so one batch's jobs no longer hold back the rest
- The web UI's Crons page describes each schedule in plain English
- The web UI's Crons page switches between all schedules, file ones from `setup.cron`, and runtime ones added with `Cosmo::API::Cron#upsert!`
- The web UI's Scheduled tab can enqueue a delayed job now, delete it, purge every delayed job of its class, or purge them all
- Durations in config and job options can combine units, such as `1h1m` or `1d12h`

### Changed

- `cosmo --setup` fully syncs `setup.cron`: it also removes schedules the file no longer lists, including the old copy left
  under the previous subject when a schedule's `stream` or name changes, which kept firing next to the new one. It tags the
  schedules it writes with an `X-File` header and removes only those, so schedules added at runtime with
  `Cosmo::API::Cron#upsert!` are never touched. Schedules written before this release carry no tag, so setup leaves them
  alone; delete a leftover copy in the web UI
- `perform_in`/`perform_at` publish a NATS `@at` schedule to `cosmo.delayed.<class>.<jid>` instead of a message the scheduler naks
  until due, which held one of the consumer's 100 pending slots per delayed job until it was due, and starved crons and due
  jobs once 100 were waiting. One `nats stream purge scheduled --subject 'cosmo.delayed.<class>.>'` drops every delayed
  job of a class. Run `cosmo --setup` first, so the `scheduled` stream takes `cosmo.delayed.>`; delayed jobs already
  queued still run

### Fixed

- Most web UI pages answered 500 when the server ran without a UTF-8 locale, such as `LANG=C`; views are now always read as UTF-8
- The web UI reported NATS as unreachable for 10s whenever a page read a stream that doesn't exist; it now checks the
  server answers before saying so
- Every firing of a cron ran with its template's jid; each firing now gets a jid of its own
- `KV#direct_values` returns `{}` for no keys instead of sending NATS an empty batched get, which it refuses with
  `408 Empty Request`. The web UI's Jobs page raised it whenever no job was running
- A batch could wait forever on a job that had already finished, when the worker timed out decrementing the batch's pending counter. The worker now retries, and no longer marks the finished job as failed
- A repeated decrement of a batch's pending counter no longer completes a batch that still has jobs running
- A job that raised an `Exception` that isn't a `StandardError`, such as `SystemStackError`, was neither retried nor moved to the dead stream, and never told its batch. It is now settled like any failed attempt

## [0.10.0] - 2026-11-04

### Added

- The web UI's Streams page shows when each stream last received a message
- `limit: { duration:, retry_in: }` accept duration strings such as `"82m"`, not only seconds
- `Job.perform_bulk(list)` enqueues one job per argument list, pipelining the publishes a thousand at a time
- `Job.set(stream:, retry:, dead:, subject:)` overrides job options for a single `perform_async`/`perform_in`/`perform_at`
- `consumers.jobs` in `cosmo.yml` can be a list of groups, flattened on load, to organize consumers by worker fleet
- `setup.cron` in `cosmo.yml` can be a list of groups to organize cron schedules

### Changed

- **Breaking:** running jobs live in a new `_cosmojobs` bucket, written by each worker's 10s heartbeat, instead of one
  `_cosmobusy` write per job. `Middleware::Busy` and `API::Stats::Busy` are gone (drop `chain.remove Cosmo::Middleware::Busy`),
  and `_cosmoprocesses` keys are now `<kind>.<host>.<pid>.<concurrency>`. After a rollout, `nats kv del _cosmobusy -f`
- The Web UI counts running jobs and processes on the server and reads only the page it shows, instead of watching whole
  buckets on every poll. "Running now" became a "Running sample", and the Busy tab has an "Order by longest" button
- The sidebar's batch badge counts up to 100 batches by direct get and shows "100+" past that

- A worker whose shutdown times out releases the messages it's still processing before it exits instead of leaving
  them for `ack_wait`: a job counts as a failed attempt with `Cosmo::JobInterruptedError`, retried after its usual
  delay or moved to `dead` without attempts left; stream messages are NAK'd and redelivered after 10s
  (`COSMO_STREAMS_RELEASE_DELAY`). The interrupted threads are then killed and get up to 5s to unwind while NATS is
  still connected, so a worker exits right after its shutdown timeout instead of waiting out a JetStream request
  timeout per busy job, and their running-job entries are cleared
- **Breaking:** `config.replicas` is `config.services.num_replicas`, named like the `num_replicas` each stream in
  `cosmo.yml` sets for itself; it only sizes Cosmo's own streams and buckets
- `API::Counter#increment`/`#incr` and `#decrement`/`#decr` log a counter that can't be written and return nil;
  `#increment!`/`#incr!` and `#decrement!`/`#decr!` raise as they used to
- A job worker skips a configured stream that doesn't exist in NATS with a warning, instead of crashing on boot
- **Breaking:** Ruby 3.2 or newer is required, Ruby 3.1 is no longer supported

### Fixed

- The Web UI's `?limit=` is kept between 1 and 100: `0` raised, and over 1024 read an empty page
- A job's `limit: { duration: }` can't be swallowed by job code rescuing `Timeout::Error` or `StandardError`
  anymore; it fails with `Cosmo::JobTimeoutError`, so the dead stream tells it apart from a `Timeout::Error` raised by
  the job's own code
- A job whose class a worker can't load, e.g. mid-deploy, runs through the server middleware with a `nil` job and
  fails with `Cosmo::JobClassNotFoundError`, so it is counted and retried as its payload's `retry` allows instead of
  going straight to `dead`; a malformed payload still goes straight to `dead` but counts as failed
- A cron job takes `retry` and `dead` from its job class instead of always the defaults
- Metrics read a period by start time instead of a `multi_last` get capped at 1024 subjects
- Web UI buttons show a pointer cursor and a fill on hover

## [0.9.0] - 2026-10-12

### Changed

- Redesigned web UI: sidebar navigation, light/dark/auto theme, an Overview page (totals, daily throughput, workers,
  queues, running jobs), per-stream consumer tables and batch cards; fonts and assets are bundled, nothing is loaded
  from a CDN. The Actions placeholder page is gone and the processes table moved to `/processes`
- The web UI refreshes after each response instead of on a fixed clock, backs off while refreshes fail, and shares
  identical refreshes between viewers for `COSMO_WEB_CACHE_TTL` seconds (default 2, 0 turns it off). While NATS is
  unreachable it answers 503 at once instead of waiting on NATS, which kept threads of a host app's Puma busy
- The NATS client keeps reconnecting through an outage instead of closing for good after nats-pure's 10 attempts
  (about 20s), which left workers and the web UI disconnected until restarted; `NATS_MAX_RECONNECT_ATTEMPTS` overrides it
- `API::Cron::Entry#schedule_headers` is split into `#schedule`, the `schedule:` option of nats-pure's publish, and
  `#headers`, the dispatch headers; Cosmo uses nats-pure 2.7's header constants and `ttl:`/`stream:` publish options
- `API::Stats::Metrics#daily` sums every job class when called without one; `API::Stream#consumers` lists consumers
- Requires nats-pure 2.7, which ships the concurrent `fetch` fixes and struct fields Cosmo used to patch in, so the
  patches are gone. nats-pure 2.7 now sends stream and KV settings 2.5 dropped: see its changelog if your app passes any

## [0.8.0] - 2026-10-08

Upgrading needs a few manual NATS steps: see [docs/23-upgrading.md](docs/23-upgrading.md).

### Added

- `Cosmo.configure` with `config.server_middleware`: a middleware chain around every job execution
- `config.client_middleware`: a middleware chain around every job enqueue, to change the payload or stop the publish
- `config.error_handlers`: callables given every error Cosmo rescues, jobs and stream batches included
- `config.logger = ...` and `config.log_level = ...` in `Cosmo.configure`; a logger without `trace` no longer raises
- Built-in config defaults: Cosmo runs without `config/cosmo.yml`, and a user file is deep-merged over the defaults;
  `cosmo --init` writes them into the project
- `config.replicas`, `config.dead` (retention, or off), `config.scheduled.enabled`, and `config.batches.expiry` in
  `Cosmo.configure` for Cosmo's own service streams
- `Cosmo::Job::Requeue`: a middleware raises it to redeliver a job later instead of failing it
- Metrics tab in the web UI: per job class runs, failures, average execution and wait time, and a per-day chart;
  `config.metrics.enabled` and `config.metrics.retention` in `Cosmo.configure`
- The web UI's batches table shows each batch's progress and pending jobs
- The web UI's processes table groups workers by jobs, streams, or both

### Changed

- **Breaking:** the `scheduled` and `dead` streams are Cosmo's, created by `cosmo --setup`: listing them under
  `setup.jobs`/`consumers.jobs` raises `ConfigError`, as does `batch_expiry` (now `config.batches.expiry`). Listing
  your own `setup.jobs` replaces the built-in `default` stream
- **Breaking:** the `dead` stream uses `workqueue` retention instead of `limits`. NATS can't change retention in place,
  so delete an existing one (`nats stream rm dead`, dropping its jobs) before `cosmo --setup`
- **Breaking:** Cosmo's internal streams and KV buckets are named `_cosmo<domain>`: `_cosmostats` is `_cosmototals`, and
  the `cosmo_jobs_batches`, `cosmo_jobs_busy`, `cosmo_processes`, and `cosmo_jobs_limits` buckets are `_cosmobatches`,
  `_cosmobusy`, `_cosmoprocesses`, and `_cosmolimits`; nothing is migrated automatically
- **Breaking:** batch counters moved from `_cosmostats` to their own `_cosmobatches` stream, which expires them after
  `config.batches.expiry`; batches still open during the upgrade lose their progress counters
- **Breaking:** `Config.set` and `Config.to_h` are removed: streams and settings go in `cosmo.yml`, code-level setup in
  `Cosmo.configure`, and command-line flags now win over both
- **Breaking:** Sentry is the `Cosmo::Middleware::Sentry` middleware, which only traces: `require "cosmo/middleware/sentry"`,
  add it to the server middleware, and register `Cosmo::Middleware::Sentry::ERROR_HANDLER` in `config.error_handlers` to
  capture exceptions; `cosmo/sentry/auto` and `Cosmo::Sentry::JobProcessorMiddleware` are removed
- **Breaking:** jobs are enqueued through `Cosmo::Job::Enqueuer.enqueue`; `Publisher.publish_job`, `Publisher.publish_batch`,
  and `Job::Data#to_args` are removed, and `Job::Data#subject` returns the subject as a string
- The web UI's Failed total counts every failed execution, retries included, instead of only jobs that gave up
- A job class's `limit:` is enforced by `Cosmo::Middleware::Limit`, the first entry of the server middleware chain,
  instead of the job processor
- Stream processor errors are logged at error level instead of debug

### Fixed

- Stream consumers sharing one NATS stream no longer share one empty-fetch backoff, which made an idle consumer hold
  back the busy ones; backoff is kept per consumer
- The jobs page passes `page` and `limit` on to the processes table

## [0.7.0] - 2026-10-06

### Added

- Processes page in the Web UI listing every live worker with its host, IP, command line, subscriptions,
  busy threads, and state, fed by a heartbeat into the `cosmo_processes` KV bucket
- `Cosmo::Client` names its NATS connection (`cosmo-<program>-<host>-<pid>`), so a process can be
  identified in `nats server report connections` / `/connz` without cross-referencing host IPs.
  Override with `COSMO_CLIENT_NAME`
- `COSMO_JS_TIMEOUT` and `COSMO_CONNECT_TIMEOUT` make the JetStream API and TCP connect timeouts
  configurable. Defaults are unchanged (5s / 2s, as in nats-pure); raise the former per-process
  where waiting beats failing -- the web UI on a busy server -- and leave it alone for workers
- `COSMO_WEB_POLL_INTERVAL` sets the web UI's htmx auto-refresh interval (default 5s, unchanged).
- Enqueued jobs can be removed one by one from the web UI: each row has a Remove button backed by
  `DELETE /jobs/enqueued/<seq>?stream_name=<stream>`, which drops that message from the stream
- `kill -TTIN <pid>` logs every thread's backtrace at WARN, tagged with the same `tid` as regular log
  lines, so a stuck worker can be diagnosed without restarting it
- `kill -TSTP <pid>` quiets a worker (no new jobs are fetched, in-flight work finishes) and `kill -CONT <pid>`
  resumes it; `kill -USR1 <pid>` quiets it and exits once in-flight work drains
- Jobs workers can pick their streams with `--streams a,b` / `--stream a` or `COSMO_JOBS_STREAMS`; unknown names
  abort before boot. `--no-scheduler` keeps a worker off scheduled dispatch, so it fires no delayed jobs or crons
- `Cosmo::HTTPServer`: `-p/--http-port` (or `http.port`) serves `GET /health` (200 when the engine runs and NATS
  is connected, 503 otherwise) and `GET /ping` (liveness)
- `Cosmo::Batch.new(bid:)` takes your own batch id instead of a generated one
- The busy jobs page is paginated, shows each job's delivery attempt, and can stop live polling

### Changed

- Relicensed from LGPL-3.0 to MIT
- Dashboard stats live under `API::Stats` on top of base classes: `API::Busy` is now `API::Stats::Busy`,
  and `API::Counter.instance`/`#with` moved to `API::Stats::Totals`
- nats-pure is capped below 2.7, and Cosmo's nats-pure patches skip themselves where nats-pure already has the fix
- `rack`, `rackup` and `webrick` are no longer runtime dependencies: add `rack` to your Gemfile for the web UI,
  and `rack`, `rackup` and `webrick` for `Cosmo::HTTPServer`

### Fixed

- The `_cosmostats` counters stream kept every increment forever (one message per processed job). It now keeps
  only the latest message per counter (`max_msgs_per_subject: 1`); `cosmo --setup` applies this to existing
  streams, trimming them without changing the totals
- A cron job's `enqueued_at` is the time NATS fired the schedule again, not the time the scheduler
  dispatched it on. The firing's timestamp is forwarded as `X-Enqueued-At` across the re-publish, so a
  job that derives anything from `enqueued_at` is unaffected by a backlogged or restarted worker
- Dead jobs record the exception class, message and backtrace, so the web UI's Error column is no longer empty.
  The dead jobs page shows the stream a job came from and keeps expanded errors open
- `API::KV#size` stopped at 25 keys, so the web UI showed at most 25 busy jobs
- The dashboard's Scheduled count included cron templates, which the scheduled jobs page doesn't list
- The scheduler dropped a job's headers when dispatching it from the scheduled stream
- Several idle threads polling the same stream advanced its fetch backoff once each per round, reaching the
  maximum backoff after a few rounds; it now advances once per round
- `Message#nack` in stream processors raised `NoMethodError`; it is now an alias of nats-pure's `nak`
- JSON parsing works with json 3

## [0.6.0] - 2026-08-07

### Added

- `TRACE` log level, below `DEBUG` — opt in with `COSMO_LOG_LEVEL=trace`
- `Cosmo::Client#subscribe` creates an ephemeral (server-named) pull consumer when called with `consumer_name: nil`
- `Cosmo::Client#delete_consumer` — explicit server-side consumer deletion

### Fixed

- Vendored a fix for an upstream `nats-pure` bug (`NATS::JetStream::PullSubscription#fetch` raised
  `TypeError: nil can't be coerced into Float` when called concurrently on the same subscription.
  `Cosmo::Processor` no longer needs to serialize fetches per stream through a mutex to work around it,
  so the existing priority-weighted consumer list now fetches in genuine parallel for busy streams,
  as originally intended
- Bug in that same vendored `#fetch`: a message fetched right as its deadline was perceived
  to have passed got silently discarded instead of returned, occasionally dropping a job for good
  under concurrent fetches on one subscription

### Changed

- Sample `cosmo.yml`/README's scheduled-job consumer `max_deliver` raised from 1 to 5

## [0.5.1] - 2026-08-04

### Fixed

- Pause-stream spec for `Cosmo::Stream::Processor` no longer raises `TypeError`; it now parses `STREAMS_PAUSED_IDLE_SLEEP` via `Cosmo::Utils::Duration.parse` before adding to it, instead of treating the duration string as a Float

## [0.5.0] - 2026-08-04

### Added

- `Cosmo::Batch` — group jobs and fire a `:success`/`:complete` callback once the whole group finishes, including nested batches created from within a running job. The registered class is plain Ruby (`on_success(status, opts)`/`on_complete(status, opts)`), dispatched via an internal `Batch::Callback` job on the normal worker pool
- `Cosmo::API::Batch` read-model and a **Batches** tab in the web UI, listing open/finished batches with pending/succeeded/failed counts
- `Cosmo::API::KV#create` for CAS-if-absent writes without per-message TTL
- `Cosmo::API::Counter#increment`/`#decrement` accept `msg_id:` to make a redelivered notification idempotent (backed by the counter stream's `duplicate_window`)
- `retry: false` is now accepted as an alias for `retry: 0` (no retries), for both `Cosmo::Job` and the ActiveJob adapter's `cosmo_options`
- `retry_in` option to customize the delay before a failed job is redelivered
- Parse human-readable time duration to seconds

### Fixed

- A transient error while dispatching an overdue scheduled job (e.g. a slow JetStream publish) no longer kills the scheduler thread; the message is logged and NAK'd instead, so scheduled-job dispatch keeps running
- `max_retries` in `cosmo.yml` is now actually used as the default retry count for jobs that don't set their own `retry:` (previously it was inert)
- A job's `retry:` exceeding its stream's consumer `max_deliver` no longer leaves the message stranded in the stream forever; it's now capped and dead-lettered (or terminated) a delivery early, with a warning logged

### Changed

- Sample `cosmo.yml`'s `max_deliver` raised from 10 to 30 per tier, and documented as a coarse safety ceiling against runaway redelivery rather than a per-job retry budget

## [0.4.3] - 2026-07-30

### Added

- `Cosmo::Job` instances now expose `enqueued_at`, `attempt`, and `scheduled_by`, populated from the NATS message's metadata/headers alongside the existing `jid`

## [0.4.2] - 2026-07-29

### Added

- `retry_in` option for concurrency-limited jobs, to control the NAK delay when a slot can't be acquired (defaults to half of `duration`)
- Page-number pagination with gap markers (`:gap`) for the enqueued jobs list, plus improved navigation
- README examples for cron, concurrency limits, custom serializers, and integrations

### Changed

- `Cosmo::Api::Kv#set` now uses a single CAS publish instead of a get-then-retry sequence
- Concurrency slots are released via a new tombstone-free `Kv#erase`, so a released slot is indistinguishable from one reclaimed by TTL expiry

## [0.4.1] - 2026-07-24

### Added

- Sentry integration for error tracking, with improved transaction handling
- Global loading spinner with htmx indicator for job stats links
- Optimized stream iteration with gap handling and sequence skipping

### Fixed

- NATS timeout errors in the client and stream retry methods
- Integer conversion for cron schedule count

## [0.4.0] - 2026-06-15

### Added

- Cron job scheduling

### Fixed

- `NoMethodError: undefined method 'map' for nil`

## [0.3.0] - 2026-05-22

### Added

- Pause/unpause streams, tracked per-stream via metadata
- Backoff for empty stream fetches
- Initial ActiveJob integration
- Hide KV and system buckets in the web UI
- Distributed concurrency limiter with per-message TTL
- README improvements: badges, GIF walkthrough, `docker run` command for NATS

### Changed

- Moved `work_loop` into a shared base class
- Config no longer ships with defaults; it must be copied or created explicitly

### Fixed

- Missing htmx assets in the repo
- Timeout fetching messages in a busy environment where a message can disappear quickly
- HTMX poller pagination
- Path comparison in `current_page?` and `referrer?`
- Concurrent deletions in the stream processing loop

## [0.2.0] - 2026-04-30

### Added

- Web UI
- Stats page
- Integration tests for `Cosmo::Job::Processor`

### Fixed

- Same-stream fetch raising `TypeError: nil can't be coerced into Float` inside nats-pure
- Lint violations

## [0.1.4] - 2026-02-26

### Added

- `fetch_timeout` option, with improved error handling in message fetching
- Logging for NATS connection establishment

## [0.1.3] - 2026-02-20

### Added

- Debug logging for message fetching and processing

## [0.1.2] - 2026-02-18

### Added

- CLI flags passed through to config
- Only classes that called `options` are registered as consumers

### Changed

- Consumers are stored in an array instead of a hash

### Fixed

- Booting the app when creating streams

## [0.1.1] - 2026-02-17

### Added

- Engine singleton
- `start_position` option for streams
- Logger and logging statements throughout
- CLI flags, commands, and options
- Dedicated processor execution
- Additional metadata in message processing
- Application boot support, requiring Ruby files from default or configured paths
- `processors` option for streams
- Test suite and CI configuration
- RBS type signatures

### Changed

- Refactored stream processing

### Fixed

- Environment variable loading when creating a client
- Config left non-empty before a value is set
- Shutdown when no processors are running

## [0.1.0] - 2026-01-04

### Added

- Initial release: background jobs and stream processing for Ruby, backed by NATS JetStream.

[0.9.0]: https://github.com/bitsbeam/cosmonats/compare/v0.8.0...v0.9.0
[0.8.0]: https://github.com/bitsbeam/cosmonats/compare/v0.7.0...v0.8.0
[0.7.0]: https://github.com/bitsbeam/cosmonats/compare/v0.6.0...v0.7.0
[0.6.0]: https://github.com/bitsbeam/cosmonats/compare/v0.5.1...v0.6.0
[0.5.1]: https://github.com/bitsbeam/cosmonats/compare/v0.5.0...v0.5.1
[0.5.0]: https://github.com/bitsbeam/cosmonats/compare/v0.4.3...v0.5.0
[0.4.3]: https://github.com/bitsbeam/cosmonats/compare/v0.4.2...v0.4.3
[0.4.2]: https://github.com/bitsbeam/cosmonats/compare/v0.4.1...v0.4.2
[0.4.1]: https://github.com/bitsbeam/cosmonats/compare/v0.4.0...v0.4.1
[0.4.0]: https://github.com/bitsbeam/cosmonats/compare/v0.3.0...v0.4.0
[0.3.0]: https://github.com/bitsbeam/cosmonats/compare/v0.2.0...v0.3.0
[0.2.0]: https://github.com/bitsbeam/cosmonats/compare/v0.1.4...v0.2.0
[0.1.4]: https://github.com/bitsbeam/cosmonats/compare/v0.1.3...v0.1.4
[0.1.3]: https://github.com/bitsbeam/cosmonats/compare/v0.1.2...v0.1.3
[0.1.2]: https://github.com/bitsbeam/cosmonats/compare/v0.1.1...v0.1.2
[0.1.1]: https://github.com/bitsbeam/cosmonats/compare/v0.1.0...v0.1.1
[0.1.0]: https://github.com/bitsbeam/cosmonats/releases/tag/v0.1.0
