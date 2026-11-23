# G2 replacement evaluation

We tested whether a learned G2 replacement improved the FULL lineup, using 600 held-out simulated player careers and five replicates per career. The final ship gate was locked before evaluating the holdout. [Evaluation lock](g2f-lock.txt)

| Configuration | Escape rate |
|---|---:|
| Current FULL lineup | 6.03% |
| FULL with learned G2 replacement | 6.05% |
| G2 slot backed by the simpler rule | 5.98% |

Lower escape rates indicate stronger guard performance on this benchmark. The learned replacement changed the rate by +0.02 percentage points versus FULL (95% interval −0.26 to +0.31). It failed the ship gate, so the FULL lineup stayed in the game.

All three guards acted in each configuration. The simpler-rule comparison tested the G2 slot's decision policy. It left open how much each guard independently contributes and how human players experience the three-guard game.
