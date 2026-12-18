-- 仅在隔离库执行，首题、后续题、跨用户和重复提交都在事务内回滚。
BEGIN;
DO $test$
DECLARE
  uid uuid := gen_random_uuid();
  sid uuid;
  question jsonb := jsonb_build_object(
    'id', gen_random_uuid(), 'question', '如何验证事务一致性？',
    'roleId', 'general', 'dimensionKey', 'technical', 'source', 'model',
    'bankQuestionId', null, 'questionFamilyKey', 'model-atomic',
    'selectionTier', 'model_generated', 'selectionScore', null,
    'selectionReasonCode', 'model_fallback'
  );
BEGIN
  INSERT INTO auth.users(id,email,raw_user_meta_data) VALUES(uid,uid::text || '@example.com','{}');
  PERFORM set_config('request.jwt.claim.sub',uid::text,true);
  sid := (public.create_agent_interview_session('{
    "agentVersion":"agent-v3","position":"后端","difficulty":"中级","mode":"single",
    "interviewMode":"text","experienceMode":"coaching","questionCount":3,"webResearch":false
  }')->>'sessionId')::uuid;
  PERFORM public.claim_agent_operation(sid,'prepare','prepare_interview');
  PERFORM public.commit_agent_v3_preparation(sid,'prepare','prepare_interview','general','{
    "version":"plan-v3","rolePlan":[{"roleId":"general","startQuestionIndex":0,"endQuestionIndex":2}],
    "capabilityBlueprint":{"questionCount":3},"questionRoles":["general","general","general"],
    "questionDimensions":["technical","technical","technical"],"firstQuestion":{},
    "questionApplicableDimensions":[[],[],[]],"questionEvidenceGoals":[[],[],[]],
    "researchStatus":"skipped","researchSources":[]
  }','[]',question,'{}','[{"type":"agent.phase","data":{"phase":"awaiting_answer"}}]');
  UPDATE public.interview_sessions SET agent_phase='reasoning' WHERE id=sid;
  question := question || jsonb_build_object('id',gen_random_uuid(),'orderIndex',1);
  PERFORM set_config('request.jwt.claim.sub',gen_random_uuid()::text,true);
  BEGIN
    PERFORM public.commit_agent_v3_question(sid,question);
    RAISE EXCEPTION 'cross user write accepted';
  EXCEPTION WHEN no_data_found THEN NULL;
  END;
  PERFORM set_config('request.jwt.claim.sub',uid::text,true);
  BEGIN
    PERFORM public.commit_agent_v3_question(sid,question - 'selectionTier');
    RAISE EXCEPTION 'missing audit accepted';
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;
  PERFORM public.commit_agent_v3_question(sid,question);
  PERFORM public.commit_agent_v3_question(sid,question || '{"questionFamilyKey":"model-changed"}');
  IF (SELECT count(*) FROM public.interview_questions WHERE session_id=sid
      AND question_family_key='model-atomic' AND selection_tier='model_generated'
      AND selection_reason_code='model_fallback' AND selection_score IS NULL) <> 2 THEN
    RAISE EXCEPTION 'missing or overwritten selection audit';
  END IF;
END;
$test$;
ROLLBACK;
