# Run-84 discovery activation repair

Inspection at 16:06 Singapore time showed continued reasoning chunks and a pending model request begun at 16:05:05, rather than a dead provider connection. Since Resume at 16:02:01 the model repeatedly searched for a capability, received matching functions with activated=false, and searched again. The latest two-result search activated only a lower-ranked function while rejecting the highest-ranked match.

Root cause: the bounded activation set had become a lifetime admission cap. New functions were refused when full, and reversed batch insertion could consume the final available slot on a lower-ranked match. Discovery instructions still told the model to call an activated function, encouraging an unproductive loop.

The activation set now removes its least-recently activated function when admitting a new one. Reverse insertion still preserves best-first exposure, but capacity never prevents the best new matches from entering. Batch receipts report only functions retained after the batch; describe uses the same admission rule. Restored activation sets are bounded before selection. Normal permissions, allowed/denied tools, schema budgets and discovery-call limits remain enforced.

24 targeted governance, model-access and persistence tests passed, including search/describe with full activation capacity. Version 0.1.28 updates the preinstalled backend/app. No live run was restarted or replayed during the repair.
