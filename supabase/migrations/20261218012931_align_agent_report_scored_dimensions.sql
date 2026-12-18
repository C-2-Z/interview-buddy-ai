-- 用冻结评分独立复算 v3 报告。只统计已评分维度，保留零分与实际证据覆盖题数。
CREATE OR REPLACE FUNCTION public.finalize_agent_report(p_session_id uuid, p_report jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE
  v_user uuid := auth.uid();
  v_session public.interview_sessions%ROWTYPE;
  v_operation public.agent_operations%ROWTYPE;
  v_key constant text := 'finalize:report';
  v_sequence bigint;
  v_created timestamptz := now();
  v_expected integer;
  v_overall integer;
  v_dimensions jsonb;
BEGIN
  IF v_user IS NULL THEN
    RAISE EXCEPTION 'Authentication required' USING ERRCODE = '28000';
  END IF;
  SELECT s.* INTO v_session FROM public.interview_sessions s
  WHERE s.id = p_session_id AND s.user_id = v_user AND s.agent_version = 'agent-v3'
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Agent session not found' USING ERRCODE = 'P0002';
  END IF;
  SELECT o.* INTO v_operation FROM public.agent_operations o
  WHERE o.session_id = p_session_id AND o.operation_key = v_key;
  IF FOUND THEN
    IF v_operation.node_name <> 'finalize_report' THEN
      RAISE EXCEPTION 'Report operation conflict' USING ERRCODE = '23505';
    END IF;
    IF v_operation.status <> 'completed' THEN
      RAISE EXCEPTION 'Report operation incomplete' USING ERRCODE = '55000';
    END IF;
    RETURN jsonb_build_object(
      'committed', false, 'duplicate', true, 'operationKey', v_key, 'sessionId', p_session_id,
      'overallScore', (v_operation.result->>'overallScore')::integer,
      'eventSequence', v_operation.last_event_seq
    );
  END IF;

  v_expected := (v_session.agent_config->>'questionCount')::integer;
  IF v_expected IS NULL OR v_expected NOT BETWEEN 3 AND 10 OR v_session.agent_plan IS NULL
    OR (SELECT count(DISTINCT e.question_id) FROM public.question_evaluations e
        JOIN public.interview_questions q ON q.id = e.question_id AND q.session_id = e.session_id
        WHERE e.session_id = p_session_id AND e.status = 'completed') <> v_expected
  THEN
    RAISE EXCEPTION 'Missing frozen evaluations' USING ERRCODE = '22023';
  END IF;

  WITH observations AS (
    SELECT d->>'key' AS key, (d->>'weight')::numeric AS weight,
      e.dimensions->(d->>'key') AS item
    FROM jsonb_array_elements(v_session.agent_plan->'capabilityBlueprint'->'dimensions') d
    CROSS JOIN public.question_evaluations e
    WHERE e.session_id = p_session_id AND e.status = 'completed'
  ), scores AS (
    SELECT key, weight, round(avg((item->>'score')::numeric))::integer AS score,
      count(*) AS n, count(*) FILTER (WHERE jsonb_array_length(item->'evidenceIds') > 0) AS coverage
    FROM observations
    WHERE item->>'status' = 'scored' AND jsonb_typeof(item->'score') = 'number'
    GROUP BY key, weight
  )
  SELECT coalesce(round(sum(score * weight) / nullif(sum(weight), 0)), 0)::integer,
    coalesce(jsonb_object_agg(key, jsonb_build_object(
      'score', score, 'count', n, 'weight', weight, 'evidenceCoverageCount', coverage
    )), '{}'::jsonb)
  INTO v_overall, v_dimensions FROM scores;

  IF jsonb_typeof(p_report) IS DISTINCT FROM 'object' OR public._agent_json_has_sensitive_key(p_report)
    OR (p_report - ARRAY['sessionId','completedAt','overallScore','overallFeedback',
         'dimensionSummary','questionCount','researchSourceCount']) <> '{}'::jsonb
    OR p_report->>'sessionId' IS DISTINCT FROM p_session_id::text
    OR p_report->'questionCount' IS DISTINCT FROM to_jsonb(v_expected)
    OR p_report->'overallScore' IS DISTINCT FROM to_jsonb(v_overall)
    OR p_report#>'{dimensionSummary,overallScore}' IS DISTINCT FROM to_jsonb(v_overall)
    OR p_report#>'{dimensionSummary,dimensions}' IS DISTINCT FROM v_dimensions
    OR length(coalesce(p_report->>'overallFeedback','')) NOT BETWEEN 1 AND 2000
  THEN
    RAISE EXCEPTION 'Report is not based on all frozen evaluations' USING ERRCODE = '22023';
  END IF;
  v_sequence := v_session.last_event_seq + 1;
  UPDATE public.interview_sessions SET overall_score = v_overall,
    overall_feedback = p_report->>'overallFeedback', dimension_summary = p_report->'dimensionSummary',
    report_status = 'ready', status = 'completed', agent_phase = 'completed',
    last_activity_at = v_created, last_event_seq = v_sequence
  WHERE id = p_session_id;
  INSERT INTO public.agent_events(session_id, sequence, type, payload, created_at)
  VALUES (p_session_id, v_sequence, 'agent.session_completed', p_report, v_created);
  INSERT INTO public.agent_operations(
    session_id, operation_key, node_name, status, result, first_event_seq, last_event_seq, claimed_at, completed_at
  ) VALUES (
    p_session_id, v_key, 'finalize_report', 'completed', jsonb_build_object('overallScore', v_overall),
    v_sequence, v_sequence, v_created, v_created
  );
  RETURN jsonb_build_object(
    'committed', true, 'duplicate', false, 'operationKey', v_key, 'sessionId', p_session_id,
    'overallScore', v_overall, 'eventSequence', v_sequence
  );
END;
$$;
REVOKE ALL ON FUNCTION public.finalize_agent_report(uuid,jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.finalize_agent_report(uuid,jsonb) TO authenticated, service_role;
