"""Lightweight parser definition for the trace browser."""

import argparse


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="browse_traces", description="Trace browser REPL"
    )
    parser.add_argument(
        "from_dir",
        nargs="?",
        default="",
        help="path or from_dir: fim, rewrite, agents",
    )
    from wes.ai.profiles import LOCAL_PROFILES

    parser.add_argument("--profile",
                        choices=tuple(LOCAL_PROFILES),
                        help="Override the local model for s/S/m (Glimmer) and C (blind critique, original model when known, otherwise Glimmer).")
    return parser


def enable_argcomplete(parser: argparse.ArgumentParser) -> None:
    import argcomplete

    argcomplete.autocomplete(parser)
