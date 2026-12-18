# Eval: before/after token-usage measurements

Eval tests *measure* how far Manager's behaviour is from ground truth, so the same suite run before and after a change shows the delta. `index.html` visualizes that delta.

## Suites

- **Usage** replays simulated Claude Code status-line output through Manager's usage ledger. It compares the reported tokens, cost, cache hit rate and context fill with what the simulated requests actually processed. Scenarios cover steady work, an idle cold cache, `/compact`, `/clear`, concurrent sessions, a day boundary, a model switch, and a status line that refreshes only every third request.
- **ModelSwitch** counts the context a live `/model` switch makes Claude re-read uncached, across context sizes, cache states and transitions. It checks which costly switches go through unwarned, and whether cheap ones are warned about needlessly.
- **Channel** runs scripted channel traffic through the PostToolUse hook. It measures the injected text, and its carry cost (tokens × later tool calls, since injected text stays in context). It checks that posts are delivered and that the agent's picture of active claims matches the truth.
- **Profile** checks every main model × subagent model × force combination. It finds the ones whose subagent settings move Claude Code's built-in Explore and Plan agents onto a pricier model, and whether Manager warns about them.

## Rules

- **Measure, only assert invariants.** Eval tests record metrics (`EvalCase.record`) and assert only what must hold on both sides of a change (for example "no channel information is lost"). They never assert a target value, so the baseline run on the base commit passes too.
- **One adapter per suite.** Each suite reaches the code under test through `<Suite>EvalSubject`. That adapter is the only thing a feature change edits; the test bodies and metric names stay fixed so runs remain comparable by `(suite, name)`.

## Workflow

1. On the base commit: `make eval LABEL=before` (writes `build/eval/before/<suite>.json`).
2. Implement the change.
3. `make eval LABEL=after` (writes `build/eval/after/<suite>.json`).
4. Open `bench/eval/index.html` in a browser and load both folders (drop them, or use Choose files and select the JSON files from each).

The viewer groups by suite then metric, shows one column per label in load order, the delta of the last label versus the first, and a verdict (improved / regressed / same) from each metric's `better` field. For `equal` metrics it compares closeness to `truth`. Bars are scaled within each row; the tick marks truth. Load the baseline folder first.

## Real-data mode (Usage)

Set `MANAGER_EVAL_TRANSCRIPTS=<dir>` to run the Usage suite against real transcripts instead of fixtures. It is opt-in, records aggregates only, and the data and any outputs derived from it are never committed.
