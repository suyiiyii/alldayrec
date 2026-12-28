"""Pytest session helpers: avoid BLAS/worker oversubscription under xdist, release SQLite FDs, and trim audio chunks."""
import os
import shutil

if os.environ.get("PYTEST_XDIST_WORKER"):
    for _var in ("OPENBLAS_NUM_THREADS", "OMP_NUM_THREADS", "MKL_NUM_THREADS"):
        os.environ.setdefault(_var, "1")

import pytest

from alldayrec import db


@pytest.hookimpl(optionalhook=True)
def pytest_xdist_auto_num_workers(config):
    # Many tests exercise real SQLite WAL fsyncs and wall-clock asyncio loops; capping `auto` at 4 avoids disk I/O
    # starvation on high-core hosts while still saturating 4-vCPU CI runners (pass `-n N` explicitly to override).
    return min(os.cpu_count() or 1, 4)


@pytest.hookimpl(tryfirst=True, hookwrapper=True)
def pytest_runtest_makereport(item, call):
    outcome = yield
    rep = outcome.get_result()
    setattr(item, f"_rep_{rep.when}", rep)


@pytest.fixture(autouse=True)
def _cleanup_test_resources(request):
    yield
    db.close_thread()
    rep = getattr(request.node, "_rep_call", None)
    if rep is not None and rep.passed and "tmp_path" in request.fixturenames:
        tmp = request.node.funcargs.get("tmp_path")
        if tmp is not None and tmp.exists():
            root = tmp.resolve()
            for d in list(root.rglob("chunks")):
                if d.is_dir() and not d.is_symlink() and d.resolve().is_relative_to(root):
                    shutil.rmtree(d, ignore_errors=True)
