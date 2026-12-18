# Chains

A chain runs groups of jobs in order. Each group is called a link. A link starts only after every job in the link
before it has finished, including any jobs they [fan out](9-batches.md#fanning-out-from-a-job-fan_out). While a chain
waits for a link, it doesn't hold a worker thread.

```ruby
class MonthlyReportJob
  include Cosmo::Job
  include Cosmo::Chain

  def perform(month)
    Account.active.find_each do |account|
      chain(key: account.id, description: "Report for #{account.name}")
        .link(ImportOrdersJob, account.id, month)
        .link(CalculateTotalsJob, account.id, month)
        .link([RenderPdfJob, account.id], [ExportCsvJob, account.id])
        .on(:complete, ReportDone, account_id: account.id)
    end
  end
end

MonthlyReportJob.perform_async("2026-11")
```

This job starts one chain per account. Each chain imports the account's orders, then calculates its totals, then
renders a PDF and exports a CSV at the same time.

You can also pass all the links at once, as a list:

```ruby
def perform(id)
  chain [ImportOrdersJob, id], [CalculateTotalsJob, id], [[RenderPdfJob, id], [ExportCsvJob, id]]
end
```

## How a job starts a chain

Add `include Cosmo::Chain` to a job, next to `include Cosmo::Job`. It gives the job a `chain` method.

Calling `chain` doesn't enqueue anything yet. It only writes the chain down. When `perform` finishes, Cosmo starts every
chain the job wrote down. If `perform` raises an error, no chain starts. The retry runs `perform` again and writes the
chains down again.

After that, `perform` never runs again for these chains. Cosmo moves each chain from link to link by itself.

A chain needs workers to wait between links, so `perform_sync` raises an error for a job that calls `chain`.

## Links

A link is one job, or several jobs that run at the same time:

```ruby
chain.link(ImportOrdersJob, id)                         # one job
chain.link([RenderPdfJob, id], [ExportCsvJob, id])      # two jobs at the same time
chain.link(ImportOrdersJob.set(stream: :imports), id)   # a job with options
```

Each link gets a name, which you see in the web UI. By default it's the first job's class name, without `Job`:
`ImportOrdersJob` becomes `import_orders`. To pick the name yourself, pass it first:
`link(:import, ImportOrdersJob, id)`.

A link is done when all of its jobs have finished, and all the jobs they fanned out too. If one of those jobs fails for
good (it's dead-lettered or dropped), the chain stops. The links after it never run.

A link can list at most 100 jobs, because Cosmo stores every listed job when the chain is written down. If a link
needs more jobs, list one job that enqueues the rest with `fan_out`. The link still waits for all of them.

## Keys

Each chain has a key. If you don't pass one, Cosmo numbers a job's chains in the order `perform` creates them: 1, 2, 3.

When `perform` loops over data that can change, such as a list of accounts, pass your own key, for example
`key: account.id`. If the job is retried, each chain then matches the one it already started. With numbers, a new or
removed account would shift them, so a retry could start a chain twice or skip one.

## When the chain is done

Add callbacks with `on`, the same way as for a [batch](9-batches.md). The callback is a class with an `on_complete` or
`on_success` method that takes `(status, options)`:

```ruby
class ReportDone
  def on_complete(status, options)
    ReportMailer.finished(options[:account_id], status[:failed].zero?).deliver_later
  end
end
```

- `on(:complete, ...)` runs when the chain ends, whether it finished or stopped after a failed link.
- `on(:success, ...)` runs only when every link finished without failures.
- `status[:total]` is the number of links that ran. `status[:failed]` is 1 if a link failed, and 0 otherwise.

## Why not call the next job yourself?

For a chain of single jobs, each job could simply call the next one with `perform_async` as its last line. A chain
does more than that:

1. **Fan-out.** A job that fans out finishes as soon as it has enqueued its jobs. If it calls the next step at its
   end, that step starts while the fanned-out jobs are still running. A chain waits for the whole link, fanned-out
   jobs included.
2. **Jobs at the same time.** When two jobs run in parallel, neither knows when the other is done, so neither can start
   the next step. A link waits for all of its jobs.
3. **Independent jobs.** A job that calls the next one always starts it, so you can't reuse that job anywhere else.
   In a chain the jobs don't know about each other, and the order is written in one place.
4. **Failures.** A failed link stops the chain, and the chain's callback reports it. A job that calls the next one has
   to decide by itself what a failure means. And if it fails after the call, its retry enqueues the next job a second
   time.
5. **Overview.** The web UI shows a chain as one run, with the state of each link, and you get one callback when it's
   done.

For single jobs that don't fan out, a chain is mostly a convenience (points 3 to 5). It really pays off when a link
fans out or has several jobs.

## How it works

A chain is made of [batches](9-batches.md), so you can follow it on the web UI's **Batches** page. For the
`MonthlyReportJob` above, with accounts 42 and 43, the batches look like this:

```
7f3a9c2e01b4d856                                MonthlyReportJob
├── 7f3a9c2e01b4d856.42                         the chain for account 42
│   ├── 7f3a9c2e01b4d856.42.import_orders       its first link
│   ├── 7f3a9c2e01b4d856.42.calculate_totals    its second link
│   └── 7f3a9c2e01b4d856.42.render_pdf          its third link
└── 7f3a9c2e01b4d856.43                         the chain for account 43
    └── ...
```

The top batch belongs to the job. Its id is the start of the job's jid. Each chain is a batch inside it, named after
the chain's key. Each link is a batch inside its chain, named after the link.

Step by step:

1. `perform` finishes. Cosmo creates the job's batch and one batch for each chain.
2. Cosmo starts the first link of each chain: it creates the link's batch and enqueues the link's jobs.
3. When all the jobs in a link are done, Cosmo starts the next link.
4. After the last link, or after a link with a failed job, the chain is done and its callbacks run.

A few things follow from this:

- If the job itself is in a batch, the job's batch sits inside it. That outer batch finishes only after all the job's
  chains are done.
- Don't call `fan_out` in a job that starts chains. Both would use the job's batch.
- A link's jobs get fixed jids, so a retry never enqueues them twice.
- A run's page in the web UI lists every link with its state: done, failed, running, waiting or skipped.
