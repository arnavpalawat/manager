# Eval: before/after token-usage measurements

Eval tests *measure* how far Manager's behaviour is from ground truth, so the same suite run before and after a change shows the delta. `index.html` visualizes that delta.

## Suites

- **Usage** - compares the token and cost figures Manager reports (ledger totals, per-session and per-model aggregates) against ground truth derived from the source transcripts or fixtures. Measures accounting error, not speed.
- **ModelSwitch** - measures what changing the active model mid-session does to the context sent and the usage attributed: tokens re-sent, attribution to the right model, and anything dropped or double counted.
- **Channel** - measures the information and size of the channel/context payloads Manager injects into a model's context, so reductions in tokens can be checked against any loss of information.
- **Profile** - measures how per-profile settings are applied (which settings reach the session, and the context cost of the profile) against the profile's declared configuration.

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
