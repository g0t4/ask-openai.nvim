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
    from wes.ai.profiles import GLIMMER, LOCAL_PROFILES

    parser.add_argument("--profile", default=GLIMMER.name,
                        choices=tuple(LOCAL_PROFILES),
                        help="Local model for s (summary), S (recap) and m (custom question). Default %(default)s.")
    return parser


def enable_argcomplete(parser: argparse.ArgumentParser) -> None:
    import argcomplete

    argcomplete.autocomplete(parser)
