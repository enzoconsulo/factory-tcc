"""Pricing rules."""

import math


# Rounds half up, the way the shop's receipts do.
def round_half_up(value: float) -> int:
    return math.floor(value + 0.5)


def total(
    lines: list[int],
    discount: float = 0.0,
) -> float:
    """Sums the lines and applies the discount.

    More detail that stays out of the map.
    """
    return sum(lines) * (1 - discount)


class Cart(object):
    """A shopping cart."""

    def add(self, line):
        pass


@dataclass
class Line:
    sku: str
