"""python -m alldayrec, the alldayrec command: the server (server.main), --infer for the inference service
(infer_server.main, for INFER_URL), `curate` for the on-demand S1 Curator Agent CLI (curator.main), or `episodes`
for the on-demand L2 Episode backfill CLI (episodes.main). Each mode is dispatched before importing the others so
lightweight commands never load the server's routes or pipelines."""
import sys


def main():
    if sys.argv[1:2] == ["pair"]:
        from alldayrec.setup import pair_cli
        pair_cli(sys.argv[2:])
        return
    if sys.argv[1:2] == ["ownership"]:
        from alldayrec.recorder_ownership import cli as ownership_cli
        raise SystemExit(ownership_cli(sys.argv[2:]))
    if len(sys.argv) > 1 and sys.argv[1] in ("status", "diagnose", "set-key"):
        from alldayrec.setup import cli
        cli(sys.argv[1:])
        return
    if len(sys.argv) > 1 and sys.argv[1] == "curate":
        from alldayrec.curator import main as run
        run(sys.argv[2:])
        return
    if len(sys.argv) > 1 and sys.argv[1] == "episodes":
        from alldayrec.episodes import main as run
        run(sys.argv[2:])
        return
    if "--infer" in sys.argv[1:]:
        sys.argv.remove("--infer")
        from alldayrec.infer_server import main as run
    else:
        from alldayrec.server import main as run
    run()


if __name__ == "__main__":
    main()
