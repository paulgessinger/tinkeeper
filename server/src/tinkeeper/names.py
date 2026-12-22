"""Comparing names. They are stored in Unicode's composed form (NFC)."""

import unicodedata


def clean(name: str) -> str:
    """Without control characters and invisible ones, except where they join emoji."""
    name = unicodedata.normalize("NFC", name)
    name = "".join(c for c in name if c.isprintable() or c.isspace() or c == "\u200d")
    name = " ".join(name.split())
    if not any(c.isprintable() and not c.isspace() for c in name):
        raise ValueError("A name needs at least one visible character")
    return name


def fold(text: str) -> str:
    """For sorting and searching: Äpfel is found as "apfel" and comes before Birnen.

    Not for telling names apart, "Pâté" and "Pate" are different ones.
    """
    decomposed = unicodedata.normalize("NFKD", text.casefold())
    return "".join(c for c in decomposed if not unicodedata.combining(c))
