# Workflows

A workflow runs groups of jobs in a set order. Each group is called a node. A node says which other nodes it waits
for, and starts only after every job in those nodes has finished, including any jobs they
[fan out](9-batches.md#fanning-out-from-a-job-fan_out). Nodes that don't wait for each other run at the same time.
While a workflow waits for a node, it doesn't hold a worker thread.

```ruby
class PublishArticleJob
  include Cosmo::Job
  include Cosmo::Workflow

  def perform(id)
    workflow(key: id, description: "Publish article #{id}") do |w|
      w.node :fetch,   FetchArticleJob, id
      w.node :parse,   ParseArticleJob, id, after: :fetch
      w.node :images,  [ResizeImagesJob, id, :small], [ResizeImagesJob, id, :large], after: :fetch
      w.node :index,   IndexArticleJob, id, after: :parse
      w.node :release, ReleaseArticleJob, id, after: [:index, :images]
    end.on(:complete, ArticleDone, id:)
  end
end

PublishArticleJob.perform_async(42)
```

First `fetch` runs. Then `parse` and `images` start together. `index` starts as soon as `parse` is done, even if
`images` is still running. `release` waits for both `index` and `images`.

When every node waits for all the work before it, use a [chain](11-chains.md) instead. It's a workflow written as a
list.

## How a job starts a workflow

Add `include Cosmo::Workflow` to a job, next to `include Cosmo::Job`. It gives the job a `workflow` method. Add nodes
in its block, or on what it returns:

```ruby
workflow(key: id).node(:fetch, FetchArticleJob, id).node(:parse, ParseArticleJob, id, after: :fetch)
```

Calling `workflow` doesn't enqueue anything yet. It only writes the workflow down. When `perform` finishes, Cosmo starts
every workflow the job wrote down. If `perform` raises an error, no workflow starts. The retry runs `perform` again and
writes the workflows down again.

After that, `perform` never runs again for these workflows. Cosmo starts each node by itself when its turn comes.

A workflow needs workers to wait between nodes, so `perform_sync` raises an error for a job that calls `workflow`.

## Nodes

A node has a name, then one job or several jobs that run at the same time:

```ruby
w.node :fetch, FetchArticleJob, id                                            # one job
w.node :images, [ResizeImagesJob, id, :small], [ResizeImagesJob, id, :large]  # two jobs at the same time
w.node :index, IndexArticleJob.set(stream: :search), id                       # a job with options
```

The name shows in the web UI, and other nodes use it in `after:`. It can hold letters, digits, `-` and `_`.

`after:` takes one name or a list of names. A node without `after:` starts right away. A node can only wait for nodes
added before it, so you add nodes in an order where everything a node waits for comes first. That way a workflow can
never wait for itself in a loop.

A node is done when all of its jobs have finished, and all the jobs they fanned out too.

A node can list at most 100 jobs, because Cosmo stores every listed job when the workflow is written down. If a node
needs more jobs, list one job that enqueues the rest with `fan_out`. The node still waits for all of them. A workflow
holds at most 100 nodes.

## When a node fails

If a job in a node fails for good (it's dead-lettered or dropped), the nodes that wait for that node never run, and
neither do the nodes that wait for those. The web UI shows them as skipped.

Nodes that don't wait for the failed node keep going. In the example, if `images` fails, `index` still runs, but
`release` is skipped.

## Keys

Each workflow has a key. If you don't pass one, Cosmo numbers a job's workflows in the order `perform` creates them:
1, 2, 3.

When `perform` loops over data that can change, such as a list of accounts, pass your own key, for example
`key: account.id`. If the job is retried, each workflow then matches the one it already started. With numbers, a new or
removed account would shift them, so a retry could start a workflow twice or skip one.

## When the workflow is done

A workflow is done when nothing is running and nothing more can start. Add callbacks with `on`, the same way as for a
[batch](9-batches.md). The callback is a class with an `on_complete` or `on_success` method that takes
`(status, options)`:

```ruby
class ArticleDone
  def on_complete(status, options)
    EditorMailer.published(options[:id], status[:failed].zero?).deliver_later
  end
end
```

- `on(:complete, ...)` runs when the workflow is done, whether or not a node failed.
- `on(:success, ...)` runs only when every node finished without failures.
- `status[:total]` is the number of nodes that ran. `status[:failed]` is the number of those that failed.

## Why not call the next job yourself?

Each job could simply call the next one with `perform_async` as its last line. A workflow does more than that:

1. **Fan-out.** A job that fans out finishes as soon as it has enqueued its jobs. If it calls the next step at its
   end, that step starts while the fanned-out jobs are still running. A workflow waits for the whole node, fanned-out
   jobs included.
2. **Waiting for several jobs.** When two jobs run in parallel, neither knows when the other is done, so neither can
   start the next step. A node waits for everything it depends on.
3. **Independent jobs.** A job that calls the next one always starts it, so you can't reuse that job anywhere else.
   In a workflow the jobs don't know about each other, and the order is written in one place.
4. **Failures.** A failed node stops what depends on it, and the workflow's callback reports it. A job that calls the
   next one has to decide by itself what a failure means. And if it fails after the call, its retry enqueues the next
   job a second time.
5. **Overview.** The web UI shows a workflow as one run, with the state of each node, and you get one callback when
   it's done.

## How it works

A workflow is made of [batches](9-batches.md), so you can follow it on the web UI's **Batches** page. For the
`PublishArticleJob` above, the batches look like this:

```
7f3a9c2e01b4d856                         PublishArticleJob
└── 7f3a9c2e01b4d856.42                  the workflow for article 42
    ├── 7f3a9c2e01b4d856.42.fetch        a node
    ├── 7f3a9c2e01b4d856.42.parse        another node
    └── ...
```

The top batch belongs to the job. Its id is the start of the job's jid. Each workflow is a batch inside it, named after
the workflow's key. Each node is a batch inside its workflow, named after the node, created when the node starts.

Step by step:

1. `perform` finishes. Cosmo creates the job's batch and one batch for each workflow.
2. Cosmo starts every node that waits for nothing: it creates the node's batch and enqueues its jobs.
3. When all the jobs in a node are done, Cosmo starts every node that was only waiting for it.
4. When nothing is running and nothing more can start, the workflow is done and its callbacks run.

A few things follow from this:

- If the job itself is in a batch, the job's batch sits inside it. That outer batch finishes only after all the job's
  workflows are done.
- Don't call `fan_out` in a job that starts workflows. Both would use the job's batch.
- A node's jobs get fixed jids, so a node started twice, by a retry or by two nodes finishing at the same moment, never
  enqueues them twice.
- A workflow's page in the web UI lists every node with its state (done, failed, running, waiting or skipped) and the
  nodes it waits for. Its summary groups the nodes that can run at the same time.
