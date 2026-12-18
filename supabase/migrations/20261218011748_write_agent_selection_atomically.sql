-- 首题与后续题在同一条 INSERT 中写入完整选题审计，避免非空约束在补写前触发。
-- 保留原函数签名、授权和事务锁。直接调用内部函数时也要校验所属用户和选题来源。

CREATE OR REPLACE FUNCTION public.commit_agent_preparation(p_session_id uuid, p_operation_key text, p_node_name text, p_current_role text, p_plan jsonb, p_sources jsonb, p_question jsonb, p_result jsonb, p_events jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
DECLARE
  v_authenticated_user UUID := auth.uid();
  v_session_user UUID;
  v_agent_version TEXT;
  v_agent_config JSONB;
  v_question_count INTEGER;
  v_operation_status TEXT;
  v_source JSONB;
  v_question_id UUID;
  v_bank_question_id UUID;
  v_selection_source TEXT;
  v_research_status TEXT;
BEGIN
  IF v_authenticated_user IS NULL THEN
    RAISE EXCEPTION 'Authentication required' USING ERRCODE = '28000';
  END IF;

  SELECT session.user_id, session.agent_version, session.agent_config
  INTO v_session_user, v_agent_version, v_agent_config
  FROM public.interview_sessions AS session
  WHERE session.id = p_session_id
  FOR UPDATE;

  IF NOT FOUND OR v_session_user <> v_authenticated_user OR v_agent_version <> 'agent-v3' THEN
    RAISE EXCEPTION 'Agent session not found' USING ERRCODE = 'P0002';
  END IF;
  v_question_count := (v_agent_config->>'questionCount')::INTEGER;

  SELECT operation.status
  INTO v_operation_status
  FROM public.agent_operations AS operation
  WHERE operation.session_id = p_session_id
    AND operation.operation_key = p_operation_key
    AND operation.node_name = p_node_name;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Agent preparation must be claimed before commit' USING ERRCODE = 'P0002';
  END IF;

  -- Replay must not attempt duplicate inserts; the canonical operation RPC returns the first result.
  IF v_operation_status = 'completed' THEN
    RETURN public.commit_agent_operation(
      p_session_id,
      p_operation_key,
      p_node_name,
      'awaiting_answer',
      p_current_role,
      p_result,
      p_events
    );
  END IF;

  IF v_operation_status <> 'running' THEN
    RAISE EXCEPTION 'Agent preparation is not running' USING ERRCODE = '55000';
  END IF;

  IF p_plan IS NULL
    OR jsonb_typeof(p_plan) <> 'object'
    OR (p_plan - ARRAY[
      'version',
      'rolePlan',
      'capabilityBlueprint',
      'questionRoles',
      'questionDimensions',
      'questionApplicableDimensions',
      'questionEvidenceGoals',
      'firstQuestion',
      'researchStatus',
      'researchSources'
    ]::TEXT[]) <> '{}'::JSONB
    OR p_plan->>'version' IS DISTINCT FROM 'plan-v3'
    OR jsonb_typeof(p_plan->'rolePlan') IS DISTINCT FROM 'array'
    OR jsonb_typeof(p_plan->'capabilityBlueprint') IS DISTINCT FROM 'object'
    OR jsonb_typeof(p_plan->'questionRoles') IS DISTINCT FROM 'array'
    OR jsonb_typeof(p_plan->'questionDimensions') IS DISTINCT FROM 'array'
    OR jsonb_typeof(p_plan->'questionApplicableDimensions') IS DISTINCT FROM 'array'
    OR jsonb_typeof(p_plan->'questionEvidenceGoals') IS DISTINCT FROM 'array'
    OR jsonb_typeof(p_plan->'firstQuestion') IS DISTINCT FROM 'object'
    OR jsonb_typeof(p_plan->'researchSources') IS DISTINCT FROM 'array'
    OR jsonb_array_length(p_plan->'questionRoles') <> v_question_count
    OR jsonb_array_length(p_plan->'questionDimensions') <> v_question_count
    OR jsonb_array_length(p_plan->'questionApplicableDimensions') <> v_question_count
    OR jsonb_array_length(p_plan->'questionEvidenceGoals') <> v_question_count
    OR (p_plan->'capabilityBlueprint'->>'questionCount')::INTEGER <> v_question_count
    OR EXISTS (
      SELECT 1
      FROM pg_catalog.jsonb_array_elements_text(p_plan->'questionRoles') AS role(value)
      WHERE role.value NOT IN ('general', 'technical', 'manager', 'hr')
    )
    OR public._agent_json_has_sensitive_key(p_plan)
    OR pg_catalog.octet_length(p_plan::TEXT) > 131072
  THEN
    RAISE EXCEPTION 'Invalid Agent preparation plan' USING ERRCODE = '22023';
  END IF;

  v_research_status := p_plan->>'researchStatus';
  IF v_research_status IS NULL
    OR v_research_status NOT IN ('completed', 'skipped', 'failed')
  THEN
    RAISE EXCEPTION 'Invalid research status' USING ERRCODE = '22023';
  END IF;

  IF p_sources IS NULL OR jsonb_typeof(p_sources) <> 'array'
    OR jsonb_array_length(p_sources) > 15
    OR p_plan->'researchSources' <> p_sources
    OR public._agent_json_has_sensitive_key(p_sources)
  THEN
    RAISE EXCEPTION 'Invalid research sources' USING ERRCODE = '22023';
  END IF;

  FOR v_source IN
    SELECT item.value
    FROM pg_catalog.jsonb_array_elements(p_sources) AS item(value)
  LOOP
    IF jsonb_typeof(v_source) <> 'object'
      OR (v_source - ARRAY['category', 'query', 'title', 'url', 'snippet', 'fetchedAt', 'contentHash']::TEXT[]) <> '{}'::JSONB
      OR v_source->>'category' NOT IN ('company', 'role', 'industry')
      OR pg_catalog.length(COALESCE(v_source->>'query', '')) NOT BETWEEN 1 AND 300
      OR pg_catalog.length(COALESCE(v_source->>'title', '')) NOT BETWEEN 1 AND 300
      OR pg_catalog.length(COALESCE(v_source->>'url', '')) NOT BETWEEN 1 AND 2048
      OR COALESCE(v_source->>'url', '') !~ '^https?://'
      OR pg_catalog.length(COALESCE(v_source->>'snippet', '')) NOT BETWEEN 1 AND 2000
      OR COALESCE(v_source->>'contentHash', '') !~ '^[a-f0-9]{64}$'
    THEN
      RAISE EXCEPTION 'Invalid research source' USING ERRCODE = '22023';
    END IF;

    INSERT INTO public.agent_research_sources (
      session_id, category, query, title, url, snippet, fetched_at, content_hash
    ) VALUES (
      p_session_id,
      v_source->>'category',
      v_source->>'query',
      v_source->>'title',
      v_source->>'url',
      v_source->>'snippet',
      (v_source->>'fetchedAt')::TIMESTAMPTZ,
      v_source->>'contentHash'
    )
    ON CONFLICT (session_id, content_hash) DO NOTHING;
  END LOOP;

  IF p_question IS NULL
    OR jsonb_typeof(p_question) <> 'object'
    OR (p_question - ARRAY['id', 'question', 'roleId', 'dimensionKey', 'source', 'bankQuestionId',
      'questionFamilyKey', 'selectionTier', 'selectionScore', 'selectionReasonCode']::TEXT[]) <> '{}'::JSONB
  THEN
    RAISE EXCEPTION 'Invalid prepared question' USING ERRCODE = '22023';
  END IF;

  BEGIN
    v_question_id := (p_question->>'id')::UUID;
    IF NULLIF(p_question->>'bankQuestionId', '') IS NOT NULL THEN
      v_bank_question_id := (p_question->>'bankQuestionId')::UUID;
    END IF;
  EXCEPTION WHEN invalid_text_representation THEN
    RAISE EXCEPTION 'Invalid prepared question id' USING ERRCODE = '22023';
  END;

  v_selection_source := p_question->>'source';
  IF pg_catalog.length(COALESCE(p_question->>'question', '')) NOT BETWEEN 1 AND 5000
    OR p_question->>'roleId' NOT IN ('general', 'technical', 'manager', 'hr')
    OR p_question->>'roleId' IS DISTINCT FROM p_current_role
    OR p_question->>'roleId' IS DISTINCT FROM p_plan->'questionRoles'->>0
    OR pg_catalog.length(COALESCE(p_question->>'dimensionKey', '')) NOT BETWEEN 1 AND 100
    OR p_question->>'dimensionKey' IS DISTINCT FROM p_plan->'questionDimensions'->>0
    OR v_selection_source NOT IN ('bank', 'model')
    OR (v_selection_source = 'bank' AND v_bank_question_id IS NULL)
    OR (v_selection_source = 'model' AND v_bank_question_id IS NOT NULL)
  THEN
    RAISE EXCEPTION 'Invalid prepared question fields' USING ERRCODE = '22023';
  END IF;

  IF v_bank_question_id IS NOT NULL
    AND NOT EXISTS (SELECT 1 FROM public.question_bank WHERE id = v_bank_question_id)
  THEN
    RAISE EXCEPTION 'Question bank source not found' USING ERRCODE = 'P0002';
  END IF;

  PERFORM public._validate_agent_v3_question_selection(p_session_id, p_question);
  INSERT INTO public.interview_questions (
    id,
    session_id,
    order_index,
    question,
    role_id,
    dimension_key,
    selection_source,
    bank_question_id,
    plan_version,
    question_family_key, selection_tier, selection_score, selection_reason_code
  ) VALUES (
    v_question_id,
    p_session_id,
    0,
    p_question->>'question',
    p_question->>'roleId',
    p_question->>'dimensionKey',
    v_selection_source,
    v_bank_question_id,
    'plan-v3',
    p_question->>'questionFamilyKey', p_question->>'selectionTier',
    (p_question->>'selectionScore')::INTEGER, p_question->>'selectionReasonCode'
  );

  UPDATE public.interview_sessions
  SET agent_plan = p_plan,
      research_status = v_research_status,
      prepared_at = now()
  WHERE id = p_session_id;

  RETURN public.commit_agent_operation(
    p_session_id,
    p_operation_key,
    p_node_name,
    'awaiting_answer',
    p_current_role,
    p_result,
    p_events
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.commit_agent_next_question(p_session_id uuid, p_question jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
DECLARE
  v_authenticated_user UUID := auth.uid();
  v_session public.interview_sessions%ROWTYPE;
  v_operation public.agent_operations%ROWTYPE;
  v_operation_key TEXT;
  v_question_id UUID;
  v_bank_question_id UUID;
  v_order_index INTEGER;
  v_order_numeric NUMERIC;
  v_role_id TEXT;
  v_dimension_key TEXT;
  v_source TEXT;
  v_stage JSONB;
  v_role_changed BOOLEAN;
  v_first_event_sequence BIGINT;
  v_event_sequence BIGINT;
  v_created_at TIMESTAMPTZ := now();
  v_result JSONB;
BEGIN
  IF v_authenticated_user IS NULL THEN
    RAISE EXCEPTION 'Authentication required' USING ERRCODE = '28000';
  END IF;
  IF p_question IS NULL
    OR jsonb_typeof(p_question) <> 'object'
    OR (p_question - ARRAY['id','orderIndex','question','roleId','dimensionKey','source','bankQuestionId',
      'questionFamilyKey', 'selectionTier', 'selectionScore', 'selectionReasonCode']::TEXT[]) <> '{}'::JSONB
    OR jsonb_typeof(p_question->'orderIndex') IS DISTINCT FROM 'number'
  THEN
    RAISE EXCEPTION 'Invalid next question payload' USING ERRCODE = '22023';
  END IF;

  BEGIN
    v_question_id := (p_question->>'id')::UUID;
    IF NULLIF(p_question->>'bankQuestionId', '') IS NOT NULL THEN
      v_bank_question_id := (p_question->>'bankQuestionId')::UUID;
    END IF;
  EXCEPTION WHEN invalid_text_representation THEN
    RAISE EXCEPTION 'Invalid next question id' USING ERRCODE = '22023';
  END;
  v_order_numeric := (p_question->>'orderIndex')::NUMERIC;
  IF v_order_numeric <> pg_catalog.trunc(v_order_numeric) OR v_order_numeric NOT BETWEEN 1 AND 9 THEN
    RAISE EXCEPTION 'Invalid next question index' USING ERRCODE = '22023';
  END IF;
  v_order_index := v_order_numeric::INTEGER;
  v_role_id := p_question->>'roleId';
  v_dimension_key := pg_catalog.btrim(COALESCE(p_question->>'dimensionKey', ''));
  v_source := p_question->>'source';
  IF v_role_id NOT IN ('general','technical','manager','hr')
    OR pg_catalog.length(v_dimension_key) NOT BETWEEN 1 AND 100
    OR v_source NOT IN ('bank','model')
    OR pg_catalog.length(COALESCE(p_question->>'question', '')) NOT BETWEEN 1 AND 5000
    OR (v_source = 'bank' AND v_bank_question_id IS NULL)
    OR (v_source = 'model' AND v_bank_question_id IS NOT NULL)
  THEN
    RAISE EXCEPTION 'Invalid next question fields' USING ERRCODE = '22023';
  END IF;

  SELECT session.*
  INTO v_session
  FROM public.interview_sessions AS session
  WHERE session.id = p_session_id
  FOR UPDATE;
  IF NOT FOUND
    OR v_session.user_id <> v_authenticated_user
    OR v_session.agent_version <> 'agent-v3'
  THEN
    RAISE EXCEPTION 'Agent session not found' USING ERRCODE = 'P0002';
  END IF;

  v_operation_key := 'question:' || v_order_index::TEXT;
  SELECT operation.*
  INTO v_operation
  FROM public.agent_operations AS operation
  WHERE operation.session_id = p_session_id
    AND operation.operation_key = v_operation_key;
  IF FOUND THEN
    IF v_operation.node_name <> 'select_question' THEN
      RAISE EXCEPTION 'Question operation conflicts with another node' USING ERRCODE = '23505';
    END IF;
    IF v_operation.status = 'completed' THEN
      RETURN jsonb_build_object(
        'committed', FALSE,
        'duplicate', TRUE,
        'operationKey', v_operation.operation_key,
        'questionId', v_operation.result->>'questionId',
        'orderIndex', (v_operation.result->>'orderIndex')::INTEGER,
        'roleId', v_operation.result->>'roleId',
        'dimensionKey', v_operation.result->>'dimensionKey',
        'eventSequence', v_operation.last_event_seq
      );
    END IF;
    RAISE EXCEPTION 'Question operation is not complete' USING ERRCODE = '55000';
  END IF;

  IF v_session.agent_phase <> 'reasoning'
    OR v_session.current_question_index IS NULL
    OR v_order_index <> v_session.current_question_index + 1
    OR v_order_index >= (v_session.agent_config->>'questionCount')::INTEGER
    OR v_session.agent_plan IS NULL
    OR v_session.agent_plan->'questionRoles'->>v_order_index IS DISTINCT FROM v_role_id
    OR v_session.agent_plan->'questionDimensions'->>v_order_index IS DISTINCT FROM v_dimension_key
  THEN
    RAISE EXCEPTION 'Next question does not match the frozen plan' USING ERRCODE = '55000';
  END IF;
  IF v_bank_question_id IS NOT NULL
    AND NOT EXISTS (SELECT 1 FROM public.question_bank WHERE id = v_bank_question_id)
  THEN
    RAISE EXCEPTION 'Question bank source not found' USING ERRCODE = 'P0002';
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.interview_questions
    WHERE session_id = p_session_id AND order_index = v_order_index
  ) THEN
    RAISE EXCEPTION 'Question index already exists' USING ERRCODE = '23505';
  END IF;

  SELECT stage.value
  INTO v_stage
  FROM pg_catalog.jsonb_array_elements(v_session.agent_plan->'rolePlan') AS stage(value)
  WHERE stage.value->>'roleId' = v_role_id
    AND v_order_index BETWEEN
      (stage.value->>'startQuestionIndex')::INTEGER
      AND (stage.value->>'endQuestionIndex')::INTEGER
  LIMIT 1;
  IF v_stage IS NULL THEN
    RAISE EXCEPTION 'Role stage not found in frozen plan' USING ERRCODE = '55000';
  END IF;

  v_role_changed := v_session."current_role" IS DISTINCT FROM v_role_id;
  v_first_event_sequence := v_session.last_event_seq + 1;
  v_event_sequence := v_session.last_event_seq;
  IF v_role_changed THEN
    v_event_sequence := v_event_sequence + 1;
    INSERT INTO public.agent_events(session_id, sequence, type, payload, created_at)
    VALUES(p_session_id, v_event_sequence, 'agent.role_changed', v_stage, v_created_at);
  END IF;
  v_event_sequence := v_event_sequence + 1;
  INSERT INTO public.agent_events(session_id, sequence, type, payload, created_at)
  VALUES(
    p_session_id,
    v_event_sequence,
    'agent.question_ready',
    jsonb_build_object(
      'id', v_question_id,
      'question', p_question->>'question',
      'orderIndex', v_order_index,
      'roleId', v_role_id,
      'dimensionKey', v_dimension_key,
      'source', v_source
    ),
    v_created_at
  );

  v_result := jsonb_build_object(
    'questionId', v_question_id,
    'orderIndex', v_order_index,
    'roleId', v_role_id,
    'dimensionKey', v_dimension_key
  );
  INSERT INTO public.agent_operations(
    session_id, operation_key, node_name, status, result,
    first_event_seq, last_event_seq, claimed_at, completed_at
  ) VALUES(
    p_session_id, v_operation_key, 'select_question', 'completed', v_result,
    v_first_event_sequence, v_event_sequence, v_created_at, v_created_at
  );

  PERFORM public._validate_agent_v3_question_selection(p_session_id, p_question);
  INSERT INTO public.interview_questions(
    id, session_id, order_index, question, role_id, dimension_key,
    selection_source, bank_question_id, plan_version,
    question_family_key, selection_tier, selection_score, selection_reason_code
  ) VALUES(
    v_question_id, p_session_id, v_order_index, p_question->>'question', v_role_id,
    v_dimension_key, v_source, v_bank_question_id, 'plan-v3',
    p_question->>'questionFamilyKey', p_question->>'selectionTier',
    (p_question->>'selectionScore')::INTEGER, p_question->>'selectionReasonCode'
  );

  UPDATE public.interview_sessions
  SET agent_phase = 'awaiting_answer',
      "current_role" = v_role_id,
      last_event_seq = v_event_sequence,
      last_activity_at = v_created_at
  WHERE id = p_session_id;

  RETURN jsonb_build_object(
    'committed', TRUE,
    'duplicate', FALSE,
    'operationKey', v_operation_key,
    'questionId', v_question_id,
    'orderIndex', v_order_index,
    'roleId', v_role_id,
    'dimensionKey', v_dimension_key,
    'eventSequence', v_event_sequence
  );
END;
$function$;

-- v3 入口完整转交已校验的请求。重复请求只返回首次结果，不再修改原题审计字段。
CREATE OR REPLACE FUNCTION public.commit_agent_v3_preparation(
  p_session_id UUID, p_operation_key TEXT, p_node_name TEXT, p_current_role TEXT,
  p_plan JSONB, p_sources JSONB, p_question JSONB, p_result JSONB, p_events JSONB
)
RETURNS JSONB LANGUAGE sql SECURITY INVOKER SET search_path = pg_catalog
AS $$
  SELECT public.commit_agent_preparation(
    p_session_id, p_operation_key, p_node_name, p_current_role,
    p_plan, p_sources, p_question, p_result, p_events
  )
$$;

CREATE OR REPLACE FUNCTION public.commit_agent_v3_question(
  p_session_id UUID, p_question JSONB
)
RETURNS JSONB LANGUAGE sql SECURITY INVOKER SET search_path = pg_catalog
AS $$ SELECT public.commit_agent_next_question(p_session_id, p_question) $$;
