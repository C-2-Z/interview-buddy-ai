/** 仅从有评分证据的题目计算报告维度与弱项。 */
import type { AgentWorkspaceQuestion } from "@/features/interview-agent/types";
import type { InterviewReportDimension } from "./types";

/** 将逐题维度评分聚合为稳定的平均分列表。 */
export function aggregateDimensions(
  questions: readonly Pick<AgentWorkspaceQuestion, "evaluation">[],
): InterviewReportDimension[] {
  const values = new Map<string, number[]>();
  for (const question of questions) {
    for (const [key, dimension] of Object.entries(question.evaluation?.dimensions ?? {})) {
      if (dimension.status !== "scored" || dimension.score === null) continue;
      values.set(key, [...(values.get(key) ?? []), dimension.score]);
    }
  }
  return [...values.entries()]
    .map(([key, scores]) => ({
      key,
      score: Math.round(scores.reduce((sum, value) => sum + value, 0) / scores.length),
      count: scores.length,
    }))
    .sort((left, right) => left.score - right.score);
}
