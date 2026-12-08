from functools import reduce


def geomean(nums: list[float]) -> float:
    return reduce(lambda x, y: x * y, nums) ** (1 / len(nums))


def format_duration(duration: float) -> str:
    """Format seconds as a duration with cumulative hours."""
    hours, remainder = divmod(int(duration), 3600)
    minutes, seconds = divmod(remainder, 60)
    return f"{hours:02d}h {minutes:02d}m {seconds:02d}s"
