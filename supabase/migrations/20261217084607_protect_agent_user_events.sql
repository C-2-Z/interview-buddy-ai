-- 新写入的用户回答只保留业务消息引用，历史行由读取端兼容，不在发布时回填。
CREATE OR REPLACE FUNCTION public.remove_answer_content_from_agent_event()
RETURNS trigger
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = pg_catalog
AS $$
BEGIN
  IF NEW.type = 'agent.message_completed' AND NEW.payload->>'role' = 'user' THEN
    NEW.payload := NEW.payload - 'content';
  END IF;
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.remove_answer_content_from_agent_event()
  FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE TRIGGER remove_answer_content_from_agent_events
BEFORE INSERT OR UPDATE OF type, payload ON public.agent_events
FOR EACH ROW EXECUTE FUNCTION public.remove_answer_content_from_agent_event();

-- 兼容曾经单独安装过此约束的库，避免锁表扫描存量记录。
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_constraint
    WHERE conrelid = 'public.agent_events'::regclass
      AND conname = 'agent_events_user_message_content_check'
  ) THEN
    ALTER TABLE public.agent_events ADD CONSTRAINT agent_events_user_message_content_check
      CHECK (type <> 'agent.message_completed' OR payload->>'role' IS DISTINCT FROM 'user'
             OR NOT (payload ? 'content')) NOT VALID;
  END IF;
END;
$$;
