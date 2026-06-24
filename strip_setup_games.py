#!/usr/bin/env python3
"""
Remove PGN games with [SetUp "1"] (custom FEN / shuffle / Chess960-style starts).

For each input file:
- Writes standard-start games to <stem>_fixed.pgn
- Appends removed games to Chess960.pgn (shared across all inputs)

Usage:
  python3 strip_setup_games.py file1.pgn file2.pgn ...
  python3 strip_setup_games.py infra/lila-openingexplorer/pgn/twic_pgn_*.pgn
"""

from __future__ import annotations

import argparse
import chess.pgn
import sys
from pathlib import Path


def fixed_output_path(input_path: Path) -> Path:
    return input_path.with_name(f"{input_path.stem}_fixed{input_path.suffix}")


def is_setup_game(game: chess.pgn.Game) -> bool:
    return game.headers.get("SetUp", "").strip() == "1"


def process_pgn_file(
    input_path: Path,
    chess960_out,
    run_header_written: set[str],
) -> tuple[int, int]:
    output_path = fixed_output_path(input_path)
    kept = 0
    removed = 0

    with open(input_path, errors="replace", encoding="utf-8") as input_file:
        with open(output_path, "w", encoding="utf-8") as fixed_out:
            while True:
                game = chess.pgn.read_game(input_file)
                if game is None:
                    break
                if is_setup_game(game):
                    if "chess960" not in run_header_written:
                        chess960_out.write(
                            f"# removed from {input_path.name} "
                            f"(run started; [SetUp \"1\"] games)\n\n"
                        )
                        run_header_written.add("chess960")
                    print(game, file=chess960_out, end="")
                    chess960_out.write("\n\n")
                    removed += 1
                else:
                    print(game, file=fixed_out, end="")
                    fixed_out.write("\n\n")
                    kept += 1

    return kept, removed


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(
        description='Split PGN: drop [SetUp "1"] games into Chess960.pgn; write the rest to *_fixed.pgn.',
    )
    parser.add_argument(
        "input_pgns",
        nargs="+",
        type=Path,
        help="Input PGN file paths",
    )
    args = parser.parse_args(argv)

    input_paths = [path.resolve() for path in args.input_pgns]
    for path in input_paths:
        if not path.is_file():
            print(f"error: not a file: {path}", file=sys.stderr)
            return 1

    chess960_path = input_paths[0].parent / "Chess960.pgn"
    run_header_written: set[str] = set()
    total_kept = 0
    total_removed = 0

    with open(chess960_path, "w", encoding="utf-8") as chess960_out:
        for input_path in input_paths:
            print(f"processing {input_path.name} ...", flush=True)
            kept, removed = process_pgn_file(input_path, chess960_out, run_header_written)
            total_kept += kept
            total_removed += removed
            print(
                f"  -> {fixed_output_path(input_path).name}: {kept} kept; "
                f"Chess960.pgn +{removed} removed",
                flush=True,
            )

    print(
        f"done: {total_kept} standard games, {total_removed} setup games -> {chess960_path}",
        flush=True,
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
