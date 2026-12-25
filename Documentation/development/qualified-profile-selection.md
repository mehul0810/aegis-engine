# Evidence-bound quality settings (#70, #132, #127)

QualifiedQualityProfiles joins the existing measured QualityProfileAdvisor,
TechniqueCatalog selection and OptionalWorkOrchestrator.Coordinator render
offers. Game-authored rows pair an exact measured profile with its technique
and parameter set, engine revision, workload and hardware scope. Require the
advisor's frame, output, feature and separate memory gates and the catalog's
actual capability/resource/evidence gates. Do not grant experimental automatic
selection. A catalog fallback cannot relabel a profile: the consumer must
supply an independent measured row for that fallback. Fixed mode returns no
selection when unavailable; it does not silently switch quality.

Use initial for a candidate, then create its renderer configuration under
existing resource admission. For adaptive transitions, obtain a shared-policy
offer, acquire the real overlap reservation, and call begin. Prepare resources
without replacing the previous generation, then finish using the current
advisor/catalog/environment and coordinator. Only a returned exact Selection
authorizes publishing its settings at the serial renderer boundary. Failed
allocation, stale evidence, unsupported technique and invalidated offer retain
the old generation. The owner retains/releases both sets under its existing
resource lifetimes; no new memory counters or scheduler are introduced.

The contract bounds 64 unique profile IDs and ranks and the catalog's existing
parameter bounds. Caller remains responsible for matching measured settings
and parameters to the actual renderer; it does not fabricate measurements,
modify the default backend or perform hardware queries. Current named
quality profiles remain opt-in until representative physical evidence exists.
Regression source verifies independently measured fallback and fixed mode
refusal; tests/build not run. End-to-end renderer application, overlap/resource
retirement, independent workload/telemetry loss/pressure and physical gates
remain unqualified.
