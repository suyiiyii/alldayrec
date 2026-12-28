"""Pure-numpy implementations of the three clustering/assignment primitives used by bank, diarist and score_case:
linear_sum_assignment (Jonker-Volgenant shortest augmenting path), agglomerative_clustering (NN-chain Lance-Williams
for average/complete/single linkage), and kmeans (KMeans++ with Lloyd iterations).

Replaces scipy.optimize.linear_sum_assignment and sklearn.cluster.{AgglomerativeClustering, KMeans} without loading
scipy or scikit-learn into the server process.
"""
from __future__ import annotations

import numpy as np


def linear_sum_assignment(cost_matrix, maximize: bool = False) -> tuple[np.ndarray, np.ndarray]:
    """Solve the linear sum assignment problem (exact minimum/maximum weight matching).

    Returns ``(row_ind, col_ind)`` as 1-D ``np.intp`` arrays of length ``min(n_rows, n_cols)``,
    sorted by ``row_ind``, matching ``scipy.optimize.linear_sum_assignment``.
    """
    cost = np.asarray(cost_matrix, dtype=np.float64)
    if cost.ndim != 2:
        raise ValueError(f"expected a 2-D cost matrix, got {cost.ndim}-D")
    if not np.all(np.isfinite(cost)):
        raise ValueError("cost matrix contains NaN or infinite entries")
    nr, nc = cost.shape
    if nr == 0 or nc == 0:
        return np.empty(0, dtype=np.intp), np.empty(0, dtype=np.intp)
    if maximize:
        cost = -cost
    transposed = nr > nc
    if transposed:
        cost = cost.T
        nr, nc = nc, nr

    # Jonker-Volgenant / shortest augmenting path (1-indexed columns; column 0 is a virtual root).
    u = np.zeros(nr + 1, dtype=np.float64)
    v = np.zeros(nc + 1, dtype=np.float64)
    p = np.zeros(nc + 1, dtype=np.intp)
    way = np.zeros(nc + 1, dtype=np.intp)

    for i in range(1, nr + 1):
        p[0] = i
        j0 = 0
        minv = np.full(nc + 1, np.inf, dtype=np.float64)
        used = np.zeros(nc + 1, dtype=bool)
        while True:
            used[j0] = True
            i0 = int(p[j0])
            unused = ~used[1:]
            row_slack = cost[i0 - 1] - u[i0] - v[1:]
            better = unused & (row_slack < minv[1:])
            if np.any(better):
                bidx = np.flatnonzero(better) + 1
                minv[bidx] = row_slack[better]
                way[bidx] = j0
            rem = np.flatnonzero(unused) + 1
            j1 = int(rem[int(np.argmin(minv[rem]))])
            delta = float(minv[j1])
            used_idx = np.flatnonzero(used)
            u[p[used_idx]] += delta
            v[used_idx] -= delta
            minv[rem] -= delta
            j0 = j1
            if p[j0] == 0:
                break
        while True:
            j1 = int(way[j0])
            p[j0] = p[j1]
            j0 = j1
            if j0 == 0:
                break

    col_ind = np.empty(nr, dtype=np.intp)
    for j in range(1, nc + 1):
        if p[j] > 0:
            col_ind[p[j] - 1] = j - 1
    row_ind = np.arange(nr, dtype=np.intp)

    if transposed:
        row_ind, col_ind = col_ind, row_ind
        order = np.argsort(row_ind, kind="stable")
        row_ind, col_ind = row_ind[order], col_ind[order]
    return row_ind, col_ind


def _pairwise_distance(X: np.ndarray, metric: str) -> np.ndarray:
    if metric == "precomputed":
        if X.ndim != 2 or X.shape[0] != X.shape[1]:
            raise ValueError("precomputed distance matrix must be square 2-D")
        D = X.copy()
    elif metric == "cosine":
        if X.ndim != 2:
            raise ValueError(f"expected a 2-D array, got {X.ndim}-D")
        norms = np.linalg.norm(X, axis=1)
        zero = norms == 0.0
        U = np.zeros_like(X)
        nz = ~zero
        U[nz] = X[nz] / norms[nz, None]
        D = np.clip(1.0 - U @ U.T, 0.0, 2.0)
        if np.any(zero):
            D[zero, :] = 1.0
            D[:, zero] = 1.0
    elif metric == "euclidean":
        if X.ndim != 2:
            raise ValueError(f"expected a 2-D array, got {X.ndim}-D")
        Xc = X - X.mean(axis=0, keepdims=True)
        sq = np.sum(Xc * Xc, axis=1)
        D = np.sqrt(np.maximum(sq[:, None] + sq[None, :] - 2.0 * (Xc @ Xc.T), 0.0))
    else:
        raise ValueError(f"unsupported metric: {metric!r}")
    D = 0.5 * (D + D.T)
    np.fill_diagonal(D, np.inf)
    return D


def agglomerative_clustering(
    X,
    *,
    n_clusters: int | None = 2,
    distance_threshold: float | None = None,
    metric: str = "cosine",
    linkage: str = "average",
) -> np.ndarray:
    """Hierarchical agglomerative clustering via the O(n^2) nearest-neighbor chain algorithm.

    Supports ``linkage`` in ``{"average", "complete", "single"}`` and ``metric`` in
    ``{"cosine", "euclidean", "precomputed"}``. Exactly one of ``n_clusters`` or
    ``distance_threshold`` controls the dendrogram cut (merges stop once linkage distance
    is ``>= distance_threshold``, matching ``sklearn.cluster.AgglomerativeClustering``).
    """
    if linkage not in ("average", "complete", "single"):
        raise ValueError(f"unsupported linkage: {linkage!r}")
    if distance_threshold is not None:
        if n_clusters is not None:
            raise ValueError("n_clusters must be None when distance_threshold is set")
        if distance_threshold < 0:
            raise ValueError("distance_threshold must be non-negative")
    else:
        if n_clusters is None:
            n_clusters = 2
        if n_clusters < 1:
            raise ValueError("n_clusters must be >= 1")

    arr = np.asarray(X, dtype=np.float64)
    if arr.ndim != 2:
        raise ValueError(f"expected a 2-D array, got {arr.ndim}-D")
    if not np.all(np.isfinite(arr)):
        raise ValueError("input contains NaN or infinite entries")
    n = arr.shape[0]
    if n == 0:
        return np.empty(0, dtype=np.intp)
    if n_clusters is not None and n_clusters > n:
        raise ValueError(f"n_clusters={n_clusters} exceeds n_samples={n}")
    if n == 1:
        return np.zeros(1, dtype=np.intp)

    D = _pairwise_distance(arr, metric)
    active = np.ones(n, dtype=bool)
    sizes = np.ones(n, dtype=np.float64)
    height = np.zeros(n, dtype=np.float64)
    merges: list[tuple[int, int, float, int]] = []
    chain: list[int] = []
    next_active = 0
    step = 0

    while step < n - 1:
        if not chain:
            while not active[next_active]:
                next_active += 1
            chain.append(next_active)
        cur = chain[-1]
        row = D[cur]
        nbr = int(np.argmin(row))
        dist = float(row[nbr])
        # Tie-break toward chain[-2] so equal distances form an immediate RNN without cycling.
        if len(chain) >= 2 and row[chain[-2]] <= dist:
            nbr = chain[-2]
            dist = float(row[nbr])
        if len(chain) >= 2 and nbr == chain[-2]:
            a = chain.pop()
            b = chain.pop()
            if a > b:
                a, b = b, a
            mdist = max(dist, float(height[a]), float(height[b]))
            merges.append((a, b, mdist, step))
            step += 1
            sa, sb = sizes[a], sizes[b]
            if linkage == "average":
                new_d = (sa * D[a] + sb * D[b]) / (sa + sb)
            elif linkage == "complete":
                new_d = np.maximum(D[a], D[b])
            else:
                new_d = np.minimum(D[a], D[b])
            new_d[~active] = np.inf
            new_d[a] = np.inf
            new_d[b] = np.inf
            D[a, :] = new_d
            D[:, a] = new_d
            D[b, :] = np.inf
            D[:, b] = np.inf
            active[b] = False
            sizes[a] = sa + sb
            height[a] = mdist
        else:
            chain.append(nbr)

    merges.sort(key=lambda t: (t[2], t[3]))
    if distance_threshold is not None:
        kept = [m for m in merges if m[2] < distance_threshold]
    else:
        kept = merges[: n - n_clusters]

    parent = list(range(n))

    def find(x: int) -> int:
        while parent[x] != x:
            parent[x] = parent[parent[x]]
            x = parent[x]
        return x

    for a, b, _, _ in kept:
        ra, rb = find(a), find(b)
        if ra != rb:
            parent[rb] = ra

    root_to_label: dict[int, int] = {}
    labels = np.empty(n, dtype=np.intp)
    for i in range(n):
        r = find(i)
        if r not in root_to_label:
            root_to_label[r] = len(root_to_label)
        labels[i] = root_to_label[r]
    return labels


def _kmeans_pp_init(Xc: np.ndarray, n_clusters: int, rng: np.random.Generator) -> np.ndarray:
    n, d = Xc.shape
    centers = np.empty((n_clusters, d), dtype=np.float64)
    n_local_trials = 2 + int(np.log(n_clusters))

    first = int(rng.integers(n))
    centers[0] = Xc[first]
    diff = Xc - centers[0]
    closest_dist_sq = np.einsum("ij,ij->i", diff, diff)
    current_pot = float(closest_dist_sq.sum())

    for c in range(1, n_clusters):
        if current_pot <= 0.0:
            centers[c] = Xc[int(rng.integers(n))]
            continue
        rand_vals = rng.random(n_local_trials) * current_pot
        cand_ids = np.searchsorted(np.cumsum(closest_dist_sq), rand_vals)
        np.clip(cand_ids, 0, n - 1, out=cand_ids)
        # Squared Euclidean distances from each candidate to all points.
        cands = Xc[cand_ids]
        dist_to_cands = np.maximum(
            np.sum(cands * cands, axis=1, keepdims=True)
            + np.sum(Xc * Xc, axis=1)[None, :]
            - 2.0 * (cands @ Xc.T),
            0.0,
        )
        new_closest = np.minimum(closest_dist_sq[None, :], dist_to_cands)
        pots = new_closest.sum(axis=1)
        best = int(np.argmin(pots))
        centers[c] = cands[best]
        closest_dist_sq = new_closest[best]
        current_pot = float(pots[best])
    return centers


def kmeans_fit(
    X,
    n_clusters: int,
    *,
    n_init: int = 10,
    max_iter: int = 300,
    tol: float = 1e-4,
    random_state: int | np.random.Generator | None = None,
) -> tuple[np.ndarray, np.ndarray, float]:
    """KMeans++ initialization + Lloyd iterations returning ``(labels, centers, inertia)``."""
    arr = np.asarray(X, dtype=np.float64)
    if arr.ndim != 2:
        raise ValueError(f"expected a 2-D array, got {arr.ndim}-D")
    if not np.all(np.isfinite(arr)):
        raise ValueError("input contains NaN or infinite entries")
    n, d = arr.shape
    if n_clusters < 1 or n_clusters > n:
        raise ValueError(f"n_clusters={n_clusters} must be in [1, {n}]")
    if n_init < 1:
        raise ValueError("n_init must be >= 1")
    if max_iter < 1:
        raise ValueError("max_iter must be >= 1")

    if n_clusters == 1:
        center = arr.mean(axis=0, keepdims=True)
        inertia = float(np.sum((arr - center) ** 2))
        return np.zeros(n, dtype=np.intp), center, inertia
    if n_clusters == n:
        return np.arange(n, dtype=np.intp), arr.copy(), 0.0

    x_mean = arr.mean(axis=0, keepdims=True)
    Xc = arr - x_mean
    x_norm_sq = np.einsum("ij,ij->i", Xc, Xc)
    tol_scaled = float(tol * np.mean(np.var(Xc, axis=0)))
    rng = random_state if isinstance(random_state, np.random.Generator) else np.random.default_rng(random_state)

    best_inertia = np.inf
    best_labels = np.zeros(n, dtype=np.intp)
    best_centers = np.zeros((n_clusters, d), dtype=np.float64)
    idx_n = np.arange(n)

    for _ in range(n_init):
        centers = _kmeans_pp_init(Xc, n_clusters, rng)
        for _it in range(max_iter):
            c_norm_sq = np.einsum("ij,ij->i", centers, centers)
            dist_sq = np.maximum(x_norm_sq[:, None] + c_norm_sq[None, :] - 2.0 * (Xc @ centers.T), 0.0)
            labels = np.argmin(dist_sq, axis=1)
            counts = np.bincount(labels, minlength=n_clusters)
            if np.any(counts == 0):
                pt_dist = dist_sq[idx_n, labels].copy()
                for c in np.flatnonzero(counts == 0):
                    # Relocate empty cluster to the point furthest from its own center in a non-singleton cluster.
                    donor = counts[labels] > 1
                    if np.any(donor):
                        cand = np.where(donor, pt_dist, -1.0)
                        far = int(np.argmax(cand))
                    else:
                        far = int(np.argmax(pt_dist))
                    counts[labels[far]] -= 1
                    labels[far] = int(c)
                    counts[c] += 1
                    pt_dist[far] = -1.0
            new_centers = np.empty_like(centers)
            for c in range(n_clusters):
                mask = labels == c
                new_centers[c] = Xc[mask].mean(axis=0) if np.any(mask) else centers[c]
            shift = float(np.sum((new_centers - centers) ** 2))
            centers = new_centers
            if shift <= tol_scaled:
                break

        c_norm_sq = np.einsum("ij,ij->i", centers, centers)
        dist_sq = np.maximum(x_norm_sq[:, None] + c_norm_sq[None, :] - 2.0 * (Xc @ centers.T), 0.0)
        labels = np.argmin(dist_sq, axis=1)
        inertia = float(dist_sq[idx_n, labels].sum())
        if inertia < best_inertia:
            best_inertia = inertia
            best_labels = labels
            best_centers = centers

    return best_labels.astype(np.intp, copy=False), best_centers + x_mean, best_inertia


def kmeans(
    X,
    n_clusters: int,
    *,
    n_init: int = 10,
    max_iter: int = 300,
    tol: float = 1e-4,
    random_state: int | np.random.Generator | None = None,
) -> np.ndarray:
    """KMeans++ clustering returning integer cluster labels ``0..n_clusters-1``."""
    labels, _, _ = kmeans_fit(
        X, n_clusters, n_init=n_init, max_iter=max_iter, tol=tol, random_state=random_state
    )
    return labels
