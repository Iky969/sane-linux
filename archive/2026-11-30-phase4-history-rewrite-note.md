# Phase 4 archive note — history rewrite decision

Date: 2026-11-30.

The earlier suggestion was to run `git filter-repo` to remove BusyBox and
kernel binaries from all history, followed by force-push of all branches and
tags.

Decision: **do not execute that rewrite.** This file is the only record of
that decision.

Reasons:

- The complete corresponding sources are already published in the permanent
  `v1.2.1-source` GitHub Release, so the GPL obligations do not depend on
  deleting historical binaries.
- Rewriting published history would invalidate PR heads, release tags, and
  existing forks/clones, and would require regenerating release assets and
  tags.
- Force-pushing all branches and tags is a destructive operation that should
  never be performed as a reflex to a license audit.
- Keeping this note preserves the rationale without pretending the rewrite was
  ever carried out.

If a future maintainer still wants to shrink history, it must be a separate,
explicitly approved migration after the source releases are final and a full
backup exists. This note does not authorize that operation.
