# Changelog

## 1.0.0

Select native or learned penalties during preparation and verify candidates
against the original constraints. XCSP3 support is optional.

## 0.5.0

**Breaking change.** Use the penalty API for native constraint evaluation.
Select library entries at model preparation and check surrogate scores against
the original predicate. Build integer and bounded affine satisfaction models
directly from XCSP3 through an optional extension.

## 0.4.23

Reuse search and communication storage across repeated solves.
Keep returned solutions independent of later searches. Reduce work when
a distance calculation can reject a candidate using its bound.

Keep progress tracking allocation costs bounded across long runs. The
regression test compares 64 and 4,096 iterations on the same solver.
