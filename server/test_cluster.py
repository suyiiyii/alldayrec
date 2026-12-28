"""Numerical and edge-case tests for pure-numpy clustering/assignment primitives (cluster.py)."""
from __future__ import annotations

import itertools
import sys

import numpy as np
import pytest

from alldayrec import bank, cluster, diarist


def _canonical(lab: np.ndarray) -> tuple[int, ...]:
    seen: dict[int, int] = {}
    out = []
    for x in lab.tolist():
        if x not in seen:
            seen[x] = len(seen)
        out.append(seen[x])
    return tuple(out)


def _brute_force_opt(M: np.ndarray, maximize: bool = False) -> float:
    nr, nc = M.shape
    if nr == 0 or nc == 0:
        return 0.0
    if nr <= nc:
        vals = [sum(M[i, cols[i]] for i in range(nr)) for cols in itertools.permutations(range(nc), nr)]
    else:
        vals = [sum(M[rows[j], j] for j in range(nc)) for rows in itertools.permutations(range(nr), nc)]
    return float(max(vals) if maximize else min(vals))


# --- linear_sum_assignment ---


def test_lsa_edge_cases():
    # Empty
    for shape in ((0, 0), (0, 3), (3, 0)):
        r, c = cluster.linear_sum_assignment(np.empty(shape))
        assert r.shape == (0,) and c.shape == (0,)
    # 1x1 positive, zero, negative
    for val in (0.0, 7.5, -12.25):
        r, c = cluster.linear_sum_assignment([[val]])
        assert r.tolist() == [0] and c.tolist() == [0]
    # 1xN and Nx1
    r, c = cluster.linear_sum_assignment([[5.0, -3.0, 2.0, -3.0]])
    assert r.tolist() == [0] and c.tolist()[0] in (1, 3)
    r, c = cluster.linear_sum_assignment([[5.0], [-3.0], [2.0]])
    assert r.tolist() == [1] and c.tolist() == [0]
    # All zeros and ties
    for shape in ((4, 4), (3, 5), (5, 3)):
        Z = np.zeros(shape)
        r, c = cluster.linear_sum_assignment(Z)
        assert len(r) == min(shape) and len(set(r)) == len(r) and len(set(c)) == len(c)
        assert np.all(np.diff(r) > 0) and float(Z[r, c].sum()) == 0.0


def test_lsa_exact_against_brute_force():
    rng = np.random.default_rng(101)
    for nr, nc in [(2, 2), (3, 3), (4, 4), (5, 5), (3, 5), (5, 3), (2, 6), (6, 2)]:
        for mode in ("normal", "neg", "ties", "mixed"):
            if mode == "normal":
                M = rng.normal(size=(nr, nc))
            elif mode == "neg":
                M = -rng.uniform(0.5, 50.0, size=(nr, nc))
            elif mode == "ties":
                M = rng.integers(-2, 3, size=(nr, nc)).astype(float)
            else:
                M = rng.integers(-20, 20, size=(nr, nc)).astype(float)
            for maximize in (False, True):
                r, c = cluster.linear_sum_assignment(M, maximize=maximize)
                assert len(r) == min(nr, nc)
                assert len(set(r.tolist())) == len(r) and len(set(c.tolist())) == len(c)
                assert np.all(np.diff(r) > 0)
                got = float(M[r, c].sum())
                want = _brute_force_opt(M, maximize=maximize)
                assert abs(got - want) <= 1e-10 * (1.0 + abs(want)), (nr, nc, mode, maximize, got, want)


def test_lsa_invalid_inputs():
    with pytest.raises(ValueError):
        cluster.linear_sum_assignment([1.0, 2.0, 3.0])
    with pytest.raises(ValueError):
        cluster.linear_sum_assignment([[1.0, np.nan], [0.0, 1.0]])
    with pytest.raises(ValueError):
        cluster.linear_sum_assignment([[1.0, np.inf], [0.0, 1.0]])


# --- agglomerative_clustering ---


def test_agglomerative_linkages_and_threshold_boundary():
    # Exact boundary: distance == threshold must NOT merge (matches sklearn AgglomerativeClustering).
    X2 = np.array([[0.0, 0.0], [1.0, 0.0]])
    assert len(set(cluster.agglomerative_clustering(X2, n_clusters=None, distance_threshold=1.0, metric="euclidean", linkage="average"))) == 2
    assert len(set(cluster.agglomerative_clustering(X2, n_clusters=None, distance_threshold=1.0 + 1e-9, metric="euclidean", linkage="average"))) == 1

    # Chain of points where single, average, and complete linkages diverge cleanly at k=2 / threshold.
    # Points on 1-D line: 0, 1, 2.2, 4.0
    # Pairwise distances: (0,1)=1.0, (1,2.2)=1.2, (2.2,4.0)=1.8, (0,2.2)=2.2, (1,4.0)=3.0, (0,4.0)=4.0
    # First merge: {0,1} at d=1.0.
    # Next distance from {0,1} to 2.2:
    #   single: min(1.2, 2.2) = 1.2  (< 1.8 to 4.0) -> merges {0,1,2.2} before {2.2,4.0} -> k=2 is {0,1,2.2}, {4.0}
    #   average: (1.2 + 2.2)/2 = 1.7 (< 1.8) -> merges {0,1,2.2} -> k=2 is {0,1,2.2}, {4.0}
    #   complete: max(1.2, 2.2) = 2.2 (> 1.8) -> merges {2.2,4.0} at 1.8 -> k=2 is {0,1}, {2.2,4.0}
    line = np.array([[0.0], [1.0], [2.2], [4.0]])
    assert _canonical(cluster.agglomerative_clustering(line, n_clusters=2, metric="euclidean", linkage="single")) == (0, 0, 0, 1)
    assert _canonical(cluster.agglomerative_clustering(line, n_clusters=2, metric="euclidean", linkage="average")) == (0, 0, 0, 1)
    assert _canonical(cluster.agglomerative_clustering(line, n_clusters=2, metric="euclidean", linkage="complete")) == (0, 0, 1, 1)

    # Now shift 4.0 -> 3.6 so (2.2, 3.6)=1.4: single merges {0,1,2.2} (1.2 < 1.4), average merges {2.2,3.6} (1.4 < 1.7)!
    line2 = np.array([[0.0], [1.0], [2.2], [3.6]])
    assert _canonical(cluster.agglomerative_clustering(line2, n_clusters=2, metric="euclidean", linkage="single")) == (0, 0, 0, 1)
    assert _canonical(cluster.agglomerative_clustering(line2, n_clusters=2, metric="euclidean", linkage="average")) == (0, 0, 1, 1)
    assert _canonical(cluster.agglomerative_clustering(line2, n_clusters=2, metric="euclidean", linkage="complete")) == (0, 0, 1, 1)

    # Distance threshold cuts on line2
    assert _canonical(cluster.agglomerative_clustering(line2, n_clusters=None, distance_threshold=1.3, metric="euclidean", linkage="single")) == (0, 0, 0, 1)
    assert _canonical(cluster.agglomerative_clustering(line2, n_clusters=None, distance_threshold=1.3, metric="euclidean", linkage="average")) == (0, 0, 1, 2)


def test_agglomerative_cosine_duplicates_and_edges():
    # Empty and singleton
    assert cluster.agglomerative_clustering(np.empty((0, 4)), n_clusters=None, distance_threshold=0.5).tolist() == []
    assert cluster.agglomerative_clustering(np.array([[1.0, 0.0]]), n_clusters=1).tolist() == [0]
    assert cluster.agglomerative_clustering(np.array([[1.0, 0.0]]), n_clusters=None, distance_threshold=0.5).tolist() == [0]

    # Exact duplicate vectors (distance 0 ties must not cycle in NN-chain)
    dup = np.array([[1.0, 0.0], [1.0, 0.0], [1.0, 0.0], [0.0, 1.0], [0.0, 1.0]])
    for linkage in ("average", "complete", "single"):
        lab = cluster.agglomerative_clustering(dup, n_clusters=2, metric="cosine", linkage=linkage)
        assert _canonical(lab) == (0, 0, 0, 1, 1)
        lab_th = cluster.agglomerative_clustering(dup, n_clusters=None, distance_threshold=0.5, metric="cosine", linkage=linkage)
        assert _canonical(lab_th) == (0, 0, 0, 1, 1)

    # Zero vector has cosine distance 1.0 to non-zero vectors
    with_zero = np.array([[1.0, 0.0], [0.99, 0.01], [0.0, 0.0]])
    lab_z = cluster.agglomerative_clustering(with_zero, n_clusters=None, distance_threshold=0.5, metric="cosine", linkage="average")
    assert _canonical(lab_z) == (0, 0, 1)

    # Precomputed symmetric distance matrix
    D = np.array([
        [0.0, 0.1, 0.9, 0.9],
        [0.1, 0.0, 0.9, 0.9],
        [0.9, 0.9, 0.0, 0.2],
        [0.9, 0.9, 0.2, 0.0],
    ])
    for linkage in ("average", "complete", "single"):
        assert _canonical(cluster.agglomerative_clustering(D, n_clusters=2, metric="precomputed", linkage=linkage)) == (0, 0, 1, 1)

    # Invalid arguments
    with pytest.raises(ValueError):
        cluster.agglomerative_clustering(dup, n_clusters=2, distance_threshold=0.5)
    with pytest.raises(ValueError):
        cluster.agglomerative_clustering(dup, n_clusters=10)
    with pytest.raises(ValueError):
        cluster.agglomerative_clustering(dup, n_clusters=2, linkage="ward")
    with pytest.raises(ValueError):
        cluster.agglomerative_clustering(dup, n_clusters=2, metric="manhattan")


def test_agglomerative_realistic_voiceprints():
    rng = np.random.default_rng(42)
    spks = rng.normal(size=(4, 192))
    spks /= np.linalg.norm(spks, axis=1, keepdims=True)
    X = np.vstack([spks[i % 4] + rng.normal(scale=0.04, size=192) for i in range(40)])
    X /= np.linalg.norm(X, axis=1, keepdims=True)
    lab = cluster.agglomerative_clustering(X, n_clusters=None, distance_threshold=0.5, metric="cosine", linkage="average")
    expected = _canonical(np.array([i % 4 for i in range(40)]))
    assert _canonical(lab) == expected


# --- kmeans ---


def test_kmeans_deterministic_and_accurate():
    rng = np.random.default_rng(7)
    centers = np.array([[0.0, 0.0], [10.0, 0.0], [0.0, 10.0]])
    X = np.vstack([c + rng.normal(scale=0.3, size=(15, 2)) for c in centers])
    l1 = cluster.kmeans(X, 3, n_init=10, random_state=0)
    l2 = cluster.kmeans(X, 3, n_init=10, random_state=0)
    assert np.array_equal(l1, l2), "same random_state must be deterministic"
    expected = _canonical(np.repeat([0, 1, 2], 15))
    assert _canonical(l1) == expected


def test_kmeans_degenerate_and_empty_cluster_boundaries():
    # k == 1 and k == n
    X = np.array([[1.0, 2.0], [3.0, 4.0], [5.0, 6.0]])
    assert cluster.kmeans(X, 1, random_state=0).tolist() == [0, 0, 0]
    assert len(set(cluster.kmeans(X, 3, random_state=0).tolist())) == 3

    # All identical points (zero variance, fewer distinct points than k): must not produce NaN or crash
    same = np.ones((8, 4), dtype=np.float64)
    lab, centers, inertia = cluster.kmeans_fit(same, 3, n_init=3, random_state=0)
    assert lab.shape == (8,) and np.all(np.isfinite(centers)) and inertia == 0.0

    # 2 distinct points with k=3 (forces empty-cluster handling cleanly)
    two_pts = np.vstack([np.zeros((5, 3)), np.ones((5, 3))])
    lab, centers, inertia = cluster.kmeans_fit(two_pts, 3, n_init=5, random_state=0)
    assert lab.shape == (10,) and np.all(np.isfinite(centers)) and inertia <= 1e-12

    # Invalid arguments
    with pytest.raises(ValueError):
        cluster.kmeans(X, 0)
    with pytest.raises(ValueError):
        cluster.kmeans(X, 4)
    with pytest.raises(ValueError):
        cluster.kmeans(np.array([[1.0, np.nan], [2.0, 3.0]]), 2)


def test_no_scipy_or_sklearn_imported_at_runtime():
    rng = np.random.default_rng(0)
    spks = [bank.unit(rng.normal(size=192)) for _ in range(3)]
    E = [bank.unit(spks[i % 3] + rng.normal(scale=0.03, size=192)) for i in range(24)]
    d = diarist.Diarist({"mic": spks[0]})
    for e in E:
        d.add(e, 2.0)
    diarist.relabel(E, [2.0] * len(E), {"mic": spks[0]})
    bank.samples([(f"c{i}", i, 1, E[i]) for i in range(12)])
    members = [{"conv": f"c{i}", "label": "S1", "device": "mic", "speech_s": 5.0} for i in range(24)]
    vec = {f"c{i}|S1": bank.unit(spks[0 if i < 12 else 1] + rng.normal(scale=0.03, size=192)) for i in range(24)}
    assert bank.halves(members, vec) is not None
    loaded = [m for m in sys.modules if m == "scipy" or m.startswith("scipy.") or m == "sklearn" or m.startswith("sklearn.")]
    assert not loaded, f"unexpected scipy/sklearn modules loaded: {loaded}"
