"""Reject infrastructure failures even if an expected assertion was printed."""
import re


def interrupted(text):
    return bool(re.search(
        r"Restarting after unexpected exit|unexpected signal|Exited with signal|"
        r"(?m:^\s*(?:error:\s*)?(?:Fatal error:|Abort trap:|Segmentation fault|"
        r"Test (?:runner|process) (?:crashed|failed|timed out)|\*\*\* Signal \d+:))|"
        r"uncaught exception|runtime failure:|Test crashed with signal|"
        r"failed to launch test|timed out enabling automation", text, re.IGNORECASE
    ))
