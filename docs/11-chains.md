# Chains

A chain is a [workflow](10-workflows.md) in which each group of jobs waits for the one before it. Each group is
called a link. When every step needs all the work before it, a chain is shorter to write than a workflow.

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

## Links

Add `include Cosmo::Chain` to a job, next to `include Cosmo::Job`. It gives the job a `chain` method. A link is one
job, or several jobs that run at the same time:

```ruby
chain.link(ImportOrdersJob, id)                         # one job
chain.link([RenderPdfJob, id], [ExportCsvJob, id])      # two jobs at the same time
chain.link(ImportOrdersJob.set(stream: :imports), id)   # a job with options
```

Each link gets a name, which you see in the web UI. By default it's the first job's class name, without `Job`:
`ImportOrdersJob` becomes `import_orders`. To pick the name yourself, pass it first:
`link(:import, ImportOrdersJob, id)`.

A link is a workflow node that waits for the link before it. If a job in a link fails for good, the links after it
are skipped. A job can start chains and workflows together, as long as each has its own key.

Everything else works as for [workflows](10-workflows.md):

- [how a job starts a chain](10-workflows.md#how-a-job-starts-a-workflow), and why `perform_sync` raises,
- the [limits](10-workflows.md#nodes): 100 jobs a link and 100 links a chain,
- [keys](10-workflows.md#keys), when `perform` loops over data that can change,
- [callbacks](10-workflows.md#when-the-workflow-is-done): `status[:total]` is the number of links that ran,
- [how it works](10-workflows.md#how-it-works) on batches.
