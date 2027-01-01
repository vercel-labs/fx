"""First-order predecessor-balanced schedules for multi-arm benchmarks.

Running `[A, B, C]` in fixed order lets DVFS or cache state from `C` carry into
`A` on every round, and cyclic shifts (`r % 3`) still leave predecessor counts
unbalanced for three or more arms. An Eulerian circuit on the complete directed
graph with self-loops visits every arm `k` times and every ordered `(prev, curr)`
transition once per `k**2`-step cycle, provided warmup ends on `cycle[-1]`.
"""
from __future__ import annotations

import dataclasses


@dataclasses.dataclass(frozen=True)
class BalancedSchedule:
    warmup: tuple[int, ...]
    measured: tuple[int, ...]
    seed_arm: int


def eulerian_cycle(arm_count: int) -> tuple[int, ...]:
    """Return a length `arm_count**2` cycle over `0..arm_count-1` where every
    ordered transition `(prev, curr)` (including `cycle[-1] -> cycle[0]`)
    appears exactly once."""
    if arm_count < 1:
        raise ValueError("arm_count must be at least 1")
    if arm_count == 1:
        return (0,)
    adj = [list(range(arm_count - 1, -1, -1)) for _ in range(arm_count)]
    stack = [0]
    circuit: list[int] = []
    while stack:
        vertex = stack[-1]
        if adj[vertex]:
            stack.append(adj[vertex].pop())
        else:
            circuit.append(stack.pop())
    circuit.reverse()
    return tuple(circuit[:-1])


def balanced_schedule(
    arm_count: int,
    runs_per_arm: int,
    *,
    warmup_per_arm: int = 0,
) -> BalancedSchedule:
    """Build a first-order predecessor-balanced schedule for `arm_count` arms.

    - `measured` visits each arm `0..arm_count-1` exactly `runs_per_arm` times.
      When `runs_per_arm` is a multiple of `arm_count`, every ordered pair
      `(prev, curr)` occurs `runs_per_arm // arm_count` times, given `seed_arm`
      runs immediately before `measured[0]`.
    - `warmup` visits each arm `warmup_per_arm` times and, when
      `warmup_per_arm > 0`, ends on `seed_arm` so `measured[0]` sees its closing
      predecessor.
    """
    if arm_count < 1:
        raise ValueError("arm_count must be at least 1")
    if runs_per_arm < 1:
        raise ValueError("runs_per_arm must be at least 1")
    if warmup_per_arm < 0:
        raise ValueError("warmup_per_arm must not be negative")

    cycle = eulerian_cycle(arm_count)
    seed_arm = cycle[-1]
    full_cycles, remainder = divmod(runs_per_arm, arm_count)
    measured: list[int] = list(cycle) * full_cycles
    for offset in range(remainder):
        measured.extend((offset + idx) % arm_count for idx in range(arm_count))

    warmup: list[int] = []
    if warmup_per_arm > 0:
        pass_order = [arm for arm in range(arm_count) if arm != seed_arm] + [seed_arm]
        for _ in range(warmup_per_arm):
            warmup.extend(pass_order)

    return BalancedSchedule(
        warmup=tuple(warmup),
        measured=tuple(measured),
        seed_arm=seed_arm,
    )
