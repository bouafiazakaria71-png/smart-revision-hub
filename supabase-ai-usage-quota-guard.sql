-- Prevent signed-in users from resetting or bypassing the daily AI quota.
-- The consume_ai_request() RPC remains able to increment today's own row by one,
-- but direct counter decrements, jumps, row reassignment, or edits to past dates fail.

CREATE OR REPLACE FUNCTION private.guard_ai_usage_daily_increment()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO ''
AS $function$
BEGIN
  IF NEW.user_id IS DISTINCT FROM OLD.user_id
     OR NEW.usage_date IS DISTINCT FROM OLD.usage_date
     OR OLD.user_id IS DISTINCT FROM (SELECT auth.uid())
     OR OLD.usage_date IS DISTINCT FROM CURRENT_DATE THEN
    RAISE EXCEPTION USING
      ERRCODE = '42501',
      MESSAGE = 'AI usage rows may only be changed by their owner for today.';
  END IF;

  IF OLD.request_count >= 25 THEN
    RAISE EXCEPTION USING
      ERRCODE = '42501',
      MESSAGE = 'AI daily usage limit reached.';
  END IF;

  IF NEW.request_count IS DISTINCT FROM OLD.request_count + 1 THEN
    RAISE EXCEPTION USING
      ERRCODE = '42501',
      MESSAGE = 'AI daily usage can only increase by one.';
  END IF;

  RETURN NEW;
END;
$function$;

REVOKE ALL ON FUNCTION private.guard_ai_usage_daily_increment()
FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS ai_usage_daily_guard_increment
ON public.ai_usage_daily;

CREATE TRIGGER ai_usage_daily_guard_increment
BEFORE UPDATE ON public.ai_usage_daily
FOR EACH ROW
EXECUTE FUNCTION private.guard_ai_usage_daily_increment();
