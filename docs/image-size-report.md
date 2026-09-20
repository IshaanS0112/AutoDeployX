# Image size report

**This file is intentionally empty of numbers.**

The optimisation in `docker/Dockerfile.api` — multi-stage build, `pip install
--user` into a throwaway builder stage, no `curl` in the runtime image,
dependency layer before source, a `.dockerignore` that excludes tests and VCS
metadata — is worth a specific number on a resume only if that number was
measured on your machine, against your images.

Estimating it and writing it down here would produce exactly the kind of
metric an interviewer can dismantle in one question. A placeholder metric is
worse than no metric.

## Fill it in

```bash
./scripts/measure-image-size.sh ../FinSight-360 finsight
./scripts/measure-image-size.sh ../StrategySphere-AI strategysphere
```

The script builds the service repo's **own** `backend/Dockerfile` (single
stage — the baseline) and this project's `docker/Dockerfile.api` (multi-stage)
from the same source tree, prints both, and appends a table below.

Every CI build also prints the sizes into the GitHub Actions job summary, so
the numbers stay current without anyone remembering to re-measure.

## What to expect, and how to talk about it

Be careful about the shape of the claim. These images install
`psycopg2-binary`, `pydantic` and `uvicorn[standard]` — all of which ship
prebuilt wheels, so there is no compiler toolchain in the baseline image to
throw away. The dramatic "1.2 GB → 180 MB" numbers come from images that
compiled something; this one does not.

What multi-stage actually removes here is `pip`, `setuptools`, `wheel` and
their metadata, plus the `curl` package and its TLS dependency chain. Real, and
smaller than a headline number.

The more defensible claim from this work is about **build time**, not size:
ordering the dependency layer before the source, plus the BuildKit GitHub
Actions cache, means a source-only commit reuses the dependency layer. Measure
that too — the pipeline's own run history gives it to you for free.

If the size reduction turns out to be modest, say so. "Multi-stage removed the
build toolchain and cut ~25%; the bigger win was build time, from N minutes to
M seconds on a source-only change" is a stronger answer than an impressive
number you cannot reproduce on the spot.

---

<!-- measure-image-size.sh appends below this line -->
