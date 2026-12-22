export type Row = {
  model: string; category: string; task: string; variant: string; round: number; ms: number; exit: number | null; status: string;
  failures?: string[]; reply?: string; steps?: number; tools?: number; asked?: boolean; input_tokens?: number; output_tokens?: number;
};

export function scored(row: Row) {
  return row.status === "pass" || row.status === "fail";
}

export function wilson95(passes: number, n: number): [number, number] | undefined {
  if (!n) return undefined;
  const z = 1.959963984540054;
  const p = passes / n;
  const denominator = 1 + z * z / n;
  const center = (p + z * z / (2 * n)) / denominator;
  const margin = z * Math.sqrt((p * (1 - p) + z * z / (4 * n)) / n) / denominator;
  return [Math.max(0, center - margin), Math.min(1, center + margin)];
}

function percent(x: number) { return `${(100 * x).toFixed(1)}%`; }

export function summarize(group: Row[]) {
  const trials = group.filter(scored);
  const n = trials.length;
  const wins = trials.filter(r => r.status === "pass").length;
  const interval = wilson95(wins, n);
  const mean = (key: "tools" | "input_tokens" | "output_tokens" | "ms", divisor = 1) => {
    const values = trials.flatMap(row => row[key] == null ? [] : [row[key]]);
    if (!values.length) return "n/a";
    return +(values.reduce((sum, x) => sum + x, 0) / values.length / divisor).toFixed(1);
  };
  return {
    pass: `${wins}/${n}`, rate: n ? percent(wins / n) : "n/a",
    "Wilson 95%": interval ? interval.map(percent).join(" to ") : "n/a",
    errors: group.length - n, asked: trials.filter(row => row.asked).length,
    avg_tools: mean("tools"), avg_in_tok: mean("input_tokens"), avg_out_tok: mean("output_tokens"), avg_s: mean("ms", 1000),
  };
}

// Call once per model and pair of variants. Keep only rounds scored on both sides.
export function pairedCases(rows: Row[], left: string, right: string) {
  const tasks = new Map<string, Map<number, Map<string, Row>>>();
  for (const row of rows) {
    if (row.variant !== left && row.variant !== right) continue;
    const rounds = tasks.get(row.task) ?? new Map<number, Map<string, Row>>();
    const pair = rounds.get(row.round) ?? new Map<string, Row>();
    pair.set(row.variant, row);
    rounds.set(row.round, pair);
    tasks.set(row.task, rounds);
  }
  return [...tasks].sort(([a], [b]) => a.localeCompare(b)).map(([task, rounds]) => {
    let leftOnly = 0, rightOnly = 0, both = 0, neither = 0, skipped = 0;
    for (const pair of rounds.values()) {
      const a = pair.get(left), b = pair.get(right);
      if (!a || !b || !scored(a) || !scored(b)) skipped++;
      else if (a.status === "pass" && b.status === "pass") both++;
      else if (a.status === "pass") leftOnly++;
      else if (b.status === "pass") rightOnly++;
      else neither++;
    }
    const pairs = rounds.size - skipped;
    const winner = !pairs ? "unscored" : leftOnly > rightOnly ? "left" : rightOnly > leftOnly ? "right" : "tie";
    return { task, pairs, leftOnly, rightOnly, both, neither, skipped, winner };
  });
}

export function report(rows: Row[], models: string[], variants: string[]) {
  const table = (data: Row[]) => Object.fromEntries(variants.map(name => [name, summarize(data.filter(r => r.variant === name))]));
  console.log("\n== By variant (all models)");
  console.table(table(rows));
  for (const model of models) {
    const group = rows.filter(row => row.model === model);
    console.log(`== ${model} by variant`);
    console.table(table(group));
    console.log(`== ${model} by category and variant`);
    const categories = [...new Set(group.map(row => row.category))].sort();
    console.table(categories.flatMap(category => {
      const summary = table(group.filter(row => row.category === category));
      return variants.map(variant => ({ category, variant, ...summary[variant] }));
    }));
    for (const [i, left] of variants.entries()) {
      for (const right of variants.slice(i + 1)) {
        const cases = pairedCases(group, left, right);
        const count = (winner: string) => cases.filter(c => c.winner === winner).length;
        console.log(`== ${model} paired cases: left=${left}, right=${right}`);
        console.table(cases);
        console.log(`Cases won: ${left} ${count("left")}, ${right} ${count("right")}, tied ${count("tie")}, unscored ${count("unscored")}`);
      }
    }
  }
}
