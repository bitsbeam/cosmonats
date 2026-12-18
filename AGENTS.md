# AGENTS.md — Cosmonats Codebase Guide

## Overview
**cosmonats** is a Ruby gem (module namespace `Cosmo`) providing background job and stream processing backed by
**NATS JetStream**. Requires Ruby ≥ 3.2. No Rails dependency — works with any framework.

---

## Architecture

```
CLI → Engine → ThreadPool
                  ├── Job::Processor   (pull-subscribes per-stream, weighted round-robin)
                  └── Stream::Processor (pull-subscribes per class/config entry)
                        ↑
                  Client (nc + js)   ← Publisher (singleton)
                        ↑
                  NATS JetStream
```

- **`Cosmo::Client`** (`lib/cosmo/client.rb`) — singleton NATS connection. `client.nc` = raw NATS, `client.js` =
  JetStream. URL from `NATS_URL` env (default `nats://localhost:4222`).
- **`Cosmo::Config`** (`lib/cosmo/config.rb`) — a `Hash` subclass holding the effective YAML config.
  `Config.load(path, overrides:)` replaces the contents with `Config.build`: the shipped `lib/cosmo/config/cosmo.yml`
  with the user's file deep-merged over it (no file → the defaults alone), then `overrides` — the CLI's `-c`/`-t`/`-p`,
  so flags always win. The one exception: a user `setup.jobs` replaces the built-in `default` job stream and consumer
  instead of merging. YAML holds user-defined things only — `scheduled`/`dead` under `setup.jobs`/`consumers.jobs`, or
  `batch_expiry`, raise `ConfigError`. `consumers.jobs` may be an array of consumer hashes (groups); `Config.read` flattens it, a stream
  repeated across groups raises `ConfigError`. `load` is the only writer of YAML keys (there is no `Config.set`). Class-level
  `[]`, `fetch`, `dig`, `load`, `server_middleware`, `services`, `scheduled`, `dead`, `batches` are delegated to the
  singleton. `Cosmo.configure { |config| }` yields the same singleton. `server_middleware` and the service settings are instance variables, not keys, so `load` keeps them.
  `config.logger=` / `config.log_level=` wrap `Logger.instance=` / `Logger.level=`; `Logger.trace` is a no-op for
  loggers without `trace`, and `Logger::Context` tags are only printed by `Logger::SimpleFormatter`.
- **`Cosmo::Engine`** (`lib/cosmo/engine.rb`) — singleton; starts `Job::Processor` and/or `Stream::Processor` sharing
  one `Utils::ThreadPool`. Traps `INT`/`TERM` (graceful shutdown), `TSTP`/`CONT` (quiet / resume fetching), and `USR1`
  (quiet, then exit once in-flight work drains), and `TTIN` (log every thread's backtrace).
- **`Cosmo::Publisher`** (`lib/cosmo/publisher.rb`) — singleton; serializes and publishes stream messages via
  `publish(subject, data, ...)`.
- **`Cosmo::Job::Enqueuer`** (`lib/cosmo/job/enqueuer.rb`) — `enqueue(class_name, args, options, batch:)`, the one
  path a job takes onto its stream, for `perform_async`/`perform_in`/`perform_at` (also via `set(...)`, `Job::Setter`, which only takes the options the
  message carries: `stream`, `retry`, `dead`, `subject`, `lane`) and the ActiveJob adapter. `enqueue_many` is `perform_bulk`:
  chunks of `CHUNK_SIZE` through `Client#publish_many` (pipelined, one ack wait per chunk), raising
  `BulkEnqueueError` (`jids`, `errors` by index) when the stream refuses jobs. Only
  `Cosmo::Job` passes `batch: Batch.current`; ActiveJob jobs never join a Cosmo batch.
- **`Cosmo::Web`** (`lib/cosmo/web.rb`) — Rack app for the monitoring UI (HTMX), served via `config.ru` or mounted
  (routes match `request.path_info`, which is mount-relative, and `Renderer#url_for` prepends `script_name`). It
  ships **no authentication** — wrap it with your own (Devise `authenticate` / route constraints when
  mounted, `Rack::Auth::Basic` standalone). It also has **no CSRF protection** yet, while exposing
  destructive routes (retry/delete dead jobs, pause streams, delete/run crons).
  `config.web.jid_link` (`Config::WebUI`; a `%{jid}`/`%{class}`/`%{stream}` URL template or a callable given the
  payload) turns job IDs into links via `Helpers::Links#jid_cell`; `config.web.bid_link` adds a link out next to a
  batch's name (`Helpers::Batches#batch_link`, whose name links to the batch's own page;
  `%{bid}`/`%{parent_id}`, or a callable given `:bid`/`:parent_id`/`:description`); only http(s) URLs, errors fall back to text.
- **`Cosmo::Heartbeat`** (`lib/cosmo/heartbeat.rb`) — started by `Engine#run`; every 10s writes this process's
  details (`hostname-pid`, IP, cmdline, subscriptions, busy, `running`/`quiet`/`stopping`) to the `_cosmoprocesses` KV
  bucket via `API::Stats::Processes`, and one entry per job it's running (`Job::Processor#jobs`: jid, class, args cut
  to 256 bytes, stream, delivery, started_at) to the `_cosmojobs` bucket via `API::Stats::Jobs`, each with a
  20s `Nats-TTL` (`Jobs::ENTRY_TTL`), so a finished job drops out without a purge request. Unregisters on graceful
  shutdown; a crashed process's entry expires by the bucket's 60s TTL, its jobs' after 20s. Those beats are
  the only record of running jobs (a job writes nothing itself), so the Web UI's busy views lag up to 10s and can
  miss a shorter job. The keys carry what the UI counts, so the server counts instead of the web process reading:
  processes are `<kind>.<host>.<pid>.<concurrency>` (the sorted keys page the Processes list, give the process and
  thread totals, and only a page's entries are read), jobs are `<stream>.<worker>.<jid>` (`Jobs#count`, per stream or
  in all, is `Client#count_messages`: a one-message direct get whose `Nats-Num-Pending` is the answer). Counts can't
  drift, because an entry is gone when its TTL ends. No view reads every entry: lists are `Registry#list`, a page of the
  sorted keys (cached 2s, `API::KV#direct_keys`) read by one `multi_last` get (`API::KV#direct_values`), and the
  Overview's running card is `Jobs#sample`, the first few entries NATS holds (`API::KV#direct_entries` with a limit,
  `Client#direct_messages`), whose rows shift as workers beat. The Busy tab's `?order=longest` is the one read of every entry
  (`Jobs#longest`, cached per Ruby process for `LONGEST_TTL` = 5s). Reads are direct gets, never a KV watch, and turn on
  `allow_direct` for the bucket first.
  `Client#last_messages` (`multi_last`) matches at most 1024 subjects, so it only reads a page of keys.
- **`Cosmo::Batch`** (`lib/cosmo/batch.rb`) — groups jobs and fires a `:success`/`:complete` callback when the group
  finishes; state lives in `Batch::Counters` (the `_cosmobatches` stream, `max_age` = `config.batches.expiry`, so an
  abandoned batch's counters expire with its KV state) plus a TTL'd KV bucket. Nested batches are created with
  `Batch.new(parent: bid)`; a nested bid is the path `<parent>.<own>` (`Batch.parent` reads it, no lookup), so its keys
  sit under the parent's: `*.meta` matches root batches, `<bid>.*.meta` a batch's children (`API::Batch#children`). The
  nested meta is written with `kv.create` after the parent's counters (fixed msg ids), which links it once, so a retried
  job can create it again.
  `hold`/`release` keep a batch open (`open_once`/`close_once`); `Job#fan_out` is a nested batch, own id the jid (its first 16 characters when generated).
  `API::Batch.finished` keeps, per Ruby process, what was read of finished batches (they no longer change). The Batches
  page lists batches without a parent; each batch has its own page (`/batches/info?bid=`): a breadcrumb from its path,
  its card, then its chain links or one page of its children (`API::Batch.page(parent:)`), each linking deeper.
- **`Cosmo::Workflow`** (`lib/cosmo/workflow.rb`) — `include Cosmo::Workflow`, next to `include Cosmo::Job`, gives a job `workflow(key:, description:) { |w| }`,
  returning a `Workflow::Run` (`node(name, *jobs, after:)`, `on`) that only records nodes as data: name, `after` (names
  of nodes added before it, so no cycles), and jobs (class name, args, `set` options), at most `JOB_LIMIT` jobs a node
  and `NODE_LIMIT` nodes. `Workflow::Starter` (prepended) starts the recorded runs once `perform` returns, inside the
  job's `fan_out` batch (`<jid>`): each run `<jid>.<key>` is held and its meta `workflow:` stores the nodes. Node
  batches `<run>.<node>` are created when they start, their jobs getting fixed jids (the node's bid with `-` for `.`,
  then `-<n>`). `Workflow.advance`, run at start and by `Workflow::Advance` (each node batch's `:complete` callback),
  reads every node's state from the bucket's leader (`Workflow.states`: an unstarted node after a failed or skipped one
  is skipped), starts the waiting nodes whose `after` are all done (a double start is harmless: fixed jids and msg ids),
  and releases the run once every node is done, failed or skipped. `API::Batch#workflow` gives the nodes' states.
- **`Cosmo::Chain`** (`lib/cosmo/chain.rb`) — `include Cosmo::Chain` includes `Workflow` and adds `chain(*links, key:,
  description:)`, returning a `Chain::Run` (a `Workflow::Run` whose `link` adds a node after the previous one, named
  after its first job's class unless given). A job can record chains and workflows together, keys shared. The
  recording job's code never runs again.
- **`Cosmo::Continuable`** (`lib/cosmo/continuable.rb`) — `include Cosmo::Continuable`, next to `include Cosmo::Job`, gives a job `step(name, start:)`
  (Rails 8.1's continuation API: `cursor`, `set!`, `advance!`, `checkpoint!`, `resumed?`). Progress (`completed`,
  `current` step and cursor, `failures`, `resumptions`) rides in the payload's `continuation`. A checkpoint `throw`s to
  `Continuable::Runner#perform` while `Job::Processor#stopping?` (not running, or quiet), and the processor publishes the
  job again (`Job::Processor#resume`: same jid, stream, `message.subject` so lane, `batch_id` without a new slot, dedup id
  `<jid>-<stream seq>`, no client middleware) and acks. An error after progress resumes after `RESUME_DELAY` via the
  scheduled stream; one before is a failure, and `retry:` counts `failures` + deliveries. Past `resumptions:` (default
  `RESUMPTIONS`) it is given up on with `ResumeLimitError`; the dead payload keeps progress without counts. Can't be
  combined with `Workflow` or `Chain`. `Engine.stopping?` answers the ActiveJob adapter's `stopping?` for Rails' own continuations.
  Waits: `step(name, in:/at:)`, `await(name, timeout:)` (inside a step only) and `fan_out` inside a step (batch
  `<fan_out id>-<step>`, waited for after the step) `throw` with `Continuation#wait` set (`token` = the job's wait
  count, plus `until`, `signal` or `batch`); `Job::Processor#park` stores the job (class, args, options, state) in the
  `_cosmowaits` KV bucket (`API::Waits`, key `job.<jid>`) and acks without notifying its batch. `Continuable.park` sets
  the waker: a `Continuable::Wake` delayed job (jid `<jid>-wake-<token>`), `Wake` as the batch's `:complete` callback,
  or a self-wake when the awaited signal is already stored (`signal.<jid>.<name>`). `Continuable.wake` claims the record
  with a revision CAS (`waking:` reason; a retry of the same reason may finish), publishes it (dedup `<jid>-wake-<token>`,
  `timeout:` in the state for a timeout) and deletes it; a stale token does nothing. A resumed `await` step reruns and
  reads the signal from KV (preferred over a timeout); signals of finished steps (`Continuation#consumed`) are deleted
  once the message is settled, or expire after `config.waits.signal_ttl` (`API::KV#put`; the bucket allows message TTLs);
  an `await` without `timeout:` gets `config.waits.max_wait`. `ctx` (≤ `CTX_LIMIT` JSON bytes) and the step's signals ride in the state. `halt!`
  `throw`s and the job finishes as a success. Waiting doesn't count toward `resumptions:`; inline waits raise.
  The Jobs page's Waiting tab reads `API::Waits` (`count` is a server-side count, as records and signals are `erase`d
  without tombstones; `page` pages the sorted `job.*` keys) and acts through `resume` (a `manual` wake), `signal!` and
  `cancel` (claims, drops the record, its signals and timer, and notifies the batch as failed). A wake by anything
  but its timer purges the wait's `Wake` timer from `scheduled` (`Continuable.drop_timer`).
- **`Cosmo::Services`** (`lib/cosmo/services.rb`) — the service streams Cosmo depends on, built on demand from the
  `Cosmo.configure` settings (never from YAML, since an initializer runs after the CLI loads it): `scheduled` stream +
  consumer (`config.scheduled.enabled`; off → no stream, no scheduler, `perform_in`/crons raise
  `SchedulingDisabledError`), `dead` (`config.dead`: retention, or off → given-up jobs are `term`ed), and the
  `_cosmototals` totals (`API::Stats::Totals`; always on, never expire) and the `_cosmobatches` batch counters,
  all `API::Counter` subclasses. `config.services.num_replicas` sizes these and the KV buckets.
  `Services.setup!` runs in `cosmo --setup`; specs get it through `create_streams`.
- **`Cosmo::API::Cron`** (`lib/cosmo/api/cron.rb`) — recurring jobs use **NATS 2.14 server-side message schedules**
  (`Nats-Schedule` headers on a template stored at `cosmo.cron.<target stream>.>`). Every template lives in the
  `scheduled` stream: NATS only lets a schedule fire at a subject its own stream covers, and rejects `discard: new`
  wherever scheduling is enabled, so confining it to one stream leaves the job streams free to pick a discard policy.
  A firing lands back in `scheduled` carrying the `X-Stream`/`X-Subject` headers copied off the template, and
  `Job::Processor#schedule_loop` dispatches it on — the same path delayed jobs take, so a `--no-scheduler` worker
  fires no crons. Nothing to elect a leader for; whatever is deployed in NATS is exactly what the UI shows.
  `cosmo --setup` calls `Cron#sync!` with `setup.cron` (skipped when the key is missing): it upserts each entry tagged with the
  `X-File` header (republishing a subject replaces its schedule), then purges every other tagged `cosmo.cron.>`
  subject, so a schedule whose stream or name changed leaves no old copy firing. It never touches a schedule without the
  tag, such as one added with `upsert!` at runtime. The scheduler strips the tag from fired jobs
  (`Job::Processor::DISPATCH_HEADERS`). It reads deployed schedules with `Client#last_messages`, so it sees at most 1024.
- **`Cosmo::Job::Limit`** (`lib/cosmo/job/limit.rb`) — distributed concurrency limiter; numbered KV slots acquired via
  CAS, auto-expired by `Nats-TTL`.
- **`Cosmo::ActiveJobAdapter`** (`lib/cosmo/active_job/`) — `config.active_job.queue_adapter = :cosmonats`; the
  ActiveJob queue name maps to a Cosmo stream. Wired up automatically inside Rails by `Cosmo::Railtie`. See
  `docs/17-active-job.md`.
- **Server middleware** (`Config#server_middleware`, `lib/cosmo/middleware/`) — a `Middleware::Chain`, registered via
  `Cosmo.configure { |config| config.server_middleware { |chain| ... } }`, that `Job::Processor#process` invokes as
  `call(job, data, message)` around `perform_job` (`job` is nil when the worker can't load the class, which
  `perform_job` then fails with `JobClassNotFoundError`, retried like any failure), inside
  the retry/DLQ rescue. It starts as `[Middleware::Limit, Middleware::Totals, Middleware::Metrics]`: Limit enforces a
  job class's `limit:` (concurrency slots via `Job::Limit`, the duration timeout) and raises `Job::Requeue` while slots
  are taken, which the processor naks with its delay instead of failing the job; Totals counts every execution, retries
  included. Logging and batch notification stay hard-wired in the processor. `perform_sync` and stream processors
  don't run it.
- **Metrics** (`Middleware::Metrics`, `API::Stats::Metrics`, `config.metrics`) — while enabled, the middleware buffers
  per (UTC day, job class) runs, failures, exec time (successes only) and first-delivery wait in memory;
  `Heartbeat#flush` writes them every 10s (and on stop) as `Nats-Incr` counters to the internal `_cosmometrics` stream
  (`max_age` = `config.metrics.retention`, created by `Services.setup!`). Subjects are
  `_cosmometrics.jobs.<YYYYMMDD>.<Class-Name>.<field>` (`::` → `-`, reversible); reads are batched direct gets
  from the period's first day (`Client#direct_messages` with `since:`, as a counter keeps only its last update), not
  `multi_last`, which refuses more than 1024 subjects. The web UI's Metrics tab (`Web::Chart` draws the SVG) shows only while enabled.
- **Client middleware** (`Config#client_middleware`) — an initially empty `Middleware::Chain` that
  `Job::Enqueuer.enqueue` invokes as `call(job_class_name, payload, stream)` around the publish (so for
  `perform_*` and the ActiveJob adapter, never `perform_sync`). `payload` is the Hash that gets published; not
  yielding stops the publish (`enqueue` returns nil) and releases the batch slot. In `enqueue_many` the block only
  marks the job; its chunk is published after the whole chunk went through the chain. `stream` is the target stream.
- **Error handlers** (`Config#error_handlers`, `Cosmo.handle_error`) — callables given `(error, context)` for every
  error Cosmo rescues: failed job attempts and rejected messages (`Job::Processor`), failing stream batches
  (`Stream::Processor`, now logged at error level), fetch, scheduler, `retry_in` and limit-slot errors. `context` has
  a `:source` plus what is known there. A raising handler is logged and skipped; `handle_error` itself doesn't log.
- **Sentry** (`lib/cosmo/middleware/sentry.rb`) — `Middleware::Sentry` (transactions only) and
  `Middleware::Sentry::ERROR_HANDLER` (exception capture), not loaded by default (needs `sentry-ruby`): apps
  `require "cosmo/middleware/sentry"` and register both themselves.

---

## Adding Jobs vs Streams

**Jobs** — one-shot tasks:
```ruby
class MyJob
  include Cosmo::Job
  options stream: :default, retry: 3, dead: true
  def perform(arg); end
end
MyJob.perform_async(arg)          # async
MyJob.perform_in(5.minutes, arg)  # delayed (uses :scheduled stream)
MyJob.perform_sync(arg)           # inline, no NATS
```

**Streams** — continuous event processors:
```ruby
class MyProcessor
  include Cosmo::Stream
  options stream: :my_stream, batch_size: 50,
          consumer: { subjects: ["events.my_processor.>"] }
  def process_one          # single message; use `message` accessor
    message.ack
  end
  # OR override process(messages) for batch
end
MyProcessor.publish({ key: "val" }, subject: "events.my_processor.thing")
```
`Stream` classes **auto-register** when `options` is called (`Config.internal[:streams]`). Streams in `app/streams/`
are eagerly loaded by the CLI.

---

## Subject & Stream Naming Conventions

- **Cosmo's internal storage**: every stream and KV bucket Cosmo keeps for itself is named `_cosmo<domain>`, one word
  per domain: streams `_cosmototals`, `_cosmometrics`, `_cosmobatches`; KV buckets `_cosmobatches`,
  `_cosmoprocesses`, `_cosmojobs`, `_cosmolimits`, `_cosmowaits` (NATS shows those as `KV__cosmo…`). The web UI's Streams page hides `_cosmo*` and
  `KV_*`. The `scheduled` and `dead` job streams keep plain names, as their subjects live in `jobs.*`
- **Job subjects**: `jobs.<stream_name>.<underscored_class_name>` — e.g. `jobs.default.send_email_job`
- **Dead letter**: `jobs.dead.<underscored_class_name>`
- **Delayed jobs** (`perform_in`/`perform_at`): one NATS `@at` schedule per job, published to `cosmo.delayed.<underscored_class_name>.<jid>` in the
  `scheduled` stream with `Nats-Schedule`, `Nats-Schedule-Target` (`jobs.scheduled.<class>`), `X-Stream` and `X-Subject`. NATS
  holds it until it is due and fires it into `jobs.scheduled.<class>`, where `Job::Processor#schedule_loop` dispatches it on
  like a cron firing. The scheduler's consumer filters on `jobs.scheduled.>`, so it never sees a delayed job before it is due
  and none holds one of its `max_ack_pending` slots; the Crons tab only reads `cosmo.cron.>`, while `/jobs/scheduled` lists
  them, each with *enqueue now* (`Stream#retry`: publish to `X-Subject`, delete the schedule) and *delete* (never a cron template), plus *purge class* and *purge all* (`Client#purge` on `cosmo.delayed.<class>.>` / `cosmo.delayed.>`;
  the class param is limited to `[a-z0-9_-]` so it can't widen the filter). A message with an `X-Execute-At` (a delayed job from before schedules) is still naked until due by the scheduler.
- **Cron jobs**: NATS copies the template's payload into every firing, so the scheduler gives each one a fresh jid
  (`Job::Processor#dispatch_payload`); a firing carries no `X-Execute-At`; the scheduler forwards its timestamp as `X-Enqueued-At` so `enqueued_at`
  on the job is the firing time rather than the dispatch time, and sets `X-Scheduled-By` for `cosmo.cron.*` schedules only
- **Stream subjects**: default `<underscored_class_name>.>` — interpolated via Ruby `format(str, name:)`
- Config YAML `subject`/`subjects` fields use `%{name}` format strings interpolated with the stream name (see
  `Config.normalize!`)

---

## Configuration Gotchas

- `max_age` and `duplicate_window` in **YAML are in seconds** — `Config.normalize!` converts to nanoseconds
  automatically.
- `message.nak(delay:)` takes **nanoseconds** directly (e.g. `30_000_000_000` = 30s). `nack` is an alias of `nak`; the
  underlying nats-pure method is `nak`.
- Retry backoff: `attempt**4 + 15` **seconds**, converted with `Config.to_ns` at NAK time
  (`Job::Processor#retry_delay`). Override per job class with the `retry_in: ->(count, exception) { seconds }` option;
  a non-numeric/non-positive return or a raise falls back to the default.
- A job's `retry:` is capped by its consumer's `max_deliver`: exceeding it dead-letters one delivery early with a
  warning rather than stranding the message (`Job::Processor#deliver_cap`).
- `fetch_timeout: 0` or negative is not rejected — `Stream::Processor#fetch_timeout` logs a warning and
  substitutes `Stream::Data::DEFAULTS[:fetch_timeout]` (10s). Job consumers ignore the configured value
  entirely (`Job::Processor#fetch_timeout`).
- Priority queues: `priority:` in consumer config fills a weighted array — higher number = polled more frequently.
- Lanes (`Job::Lane`): `lanes: N` in a job consumer's config subscribes `consumer-<stream>-lane-<n>` filtering
  `jobs.<stream>.lane-<n>.>` instead of `consumer-<stream>`. `Job::Data` puts the lane in the subject, from the `lane:`
  option, else the batch id, else the jid (`Lane.pick`: an Integer modulo N, anything else crc32'd). The `scheduled`
  stream never has lanes; a cron template's `X-Subject` stays plain and `schedule_loop` (and `API::Cron#run_now!`) routes
  each firing to a lane by its jid (`Lane.route`), while a delayed job's `X-Subject` already carries its lane. The stream's priority weighs all its lanes, each pick takes the next lane not backing off
  (`Job::Processor#next_lane`), and backoff is per consumer.

---

## Developer Workflows

```bash
# Install deps
bundle install

# Run all tests (requires live NATS — see docker-compose.yml)
bundle exec rake spec
# or
bundle exec rspec

# Lint
bundle exec rubocop

# Setup NATS streams (idempotent)
cosmo -C config/cosmo.yml --setup

# Run workers
cosmo -C config/cosmo.yml -c 10 -r ./app/jobs jobs
cosmo -C config/cosmo.yml -c 10 streams
cosmo -C config/cosmo.yml -c 10            # both

# Other flags: -t/--timeout (shutdown timeout), -v/--version, -h/--help.
# A third command, `actions`, is declared in the CLI but has no processor behind it yet.

# Start monitoring UI
bundle exec puma
```

Spin up NATS for local dev/test:
```bash
docker compose up nats
```

---

## Testing Patterns

- Specs assume a **live NATS connection**; use `destroy_streams` (from `spec/support/global_helpers.rb`) to purge
  streams between tests.
- `RSpec.shared_context "Global helpers"` is included globally; gives `client` and `destroy_streams` helpers.
- Use `perform_sync` to test job logic without NATS.
- Never write specs for the web UI (`lib/cosmo/web/`: controllers, views, assets); verify UI changes by running it.

---

## Singleton Pattern
`Client`, `Config`, `Engine`, `Publisher`, `CLI`, `Job::Limit`, `API::Stats::Totals`, `API::Stats::Processes`, `API::Stats::Jobs`, `API::Cron` all use
`@instance ||= new`. Reset between tests if needed by clearing `@instance` via `instance_variable_set`.

---

## Key Files
| Purpose | Path |
|---|---|
| Built-in config defaults (`cosmo --init` copies it; test config at `spec/support/cosmo.yml`) | `lib/cosmo/config/cosmo.yml` |
| Service streams (scheduled, dead, counters) | `lib/cosmo/services.rb` |
| Job mixin + ClassMethods | `lib/cosmo/job.rb` + `lib/cosmo/job/` |
| API base classes (KV bucket, counter, TTL'd registry) | `lib/cosmo/api/{kv,counter,registry}.rb` |
| Dashboard stats built on them (`API::Stats.summary`) | `lib/cosmo/api/stats.rb` + `lib/cosmo/api/stats/` |
| Batch grouping + callbacks | `lib/cosmo/batch.rb` + `lib/cosmo/api/batch.rb` |
| Workflows and chains of batches | `lib/cosmo/workflow.rb` + `lib/cosmo/workflow/`, `lib/cosmo/chain.rb` + `lib/cosmo/chain/` |
| Continuable jobs (steps, cursors) | `lib/cosmo/continuable.rb` + `lib/cosmo/continuable/` |
| Cron schedules (NATS 2.14) | `lib/cosmo/api/cron.rb` + `lib/cosmo/api/cron/entry.rb` |
| Concurrency limiter | `lib/cosmo/job/limit.rb` |
| ActiveJob adapter + Railtie | `lib/cosmo/active_job/` + `lib/cosmo/railtie.rb` |
| Stream mixin + registration | `lib/cosmo/stream.rb` + `lib/cosmo/stream/` |
| Server middleware chain + built-ins | `lib/cosmo/middleware.rb` + `lib/cosmo/middleware/` |
| Engine / signal handling | `lib/cosmo/engine.rb` |
| NATS client wrapper | `lib/cosmo/client.rb` |
| Structured logger | `lib/cosmo/logger.rb` |
| CLI entrypoint | `lib/cosmo/cli.rb` |
| Monitoring Rack app | `lib/cosmo/web.rb` |
| RBS type signatures | `sig/` |
| User docs (rendered at cosmonats.bitsbeam.com/docs by the website repo) | `docs/<n>-<slug>.md` |
