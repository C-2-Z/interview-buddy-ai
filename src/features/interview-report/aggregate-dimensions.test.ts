/** 报告聚合回归测试，区分有效零分、未观察与缺失数据。 */
import assert from "node:assert/strict";
import test from "node:test";
import { aggregateDimensions } from "./aggregate-dimensions";

/** 合成一个维度，模拟早退和部分评分。 */
function question(score: number | null, status: "scored" | "not_observed" = "scored") {
  return {
    evaluation: {
      overallScore: 70,
      dimensions: { design: { status, score, rationale: "测试", evidenceIds: [] } },
    },
  };
}

test("未观察项和缺失项不稀释分数，零分计入均值", () => {
  assert.deepEqual(
    aggregateDimensions([question(91), question(null), question(0), question(20, "not_observed")]),
    [{ key: "design", score: 46, count: 2 }],
  );
});

test("阶段报告没有有效维度时不生成弱项", () => {
  assert.deepEqual(aggregateDimensions([{ evaluation: null }, question(null, "not_observed")]), []);
});
