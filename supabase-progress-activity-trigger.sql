-- Keep the student's last reviewed timestamp accurate without granting write access to score columns.
BEGIN;

CREATE OR REPLACE FUNCTION public.touch_lesson_progress_updated_at()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $function$
BEGIN
  NEW.updated_at := now();
  RETURN NEW;
END;
$function$;

REVOKE ALL ON FUNCTION public.touch_lesson_progress_updated_at() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS touch_lesson_progress_updated_at_trigger ON public.lesson_progress;
CREATE TRIGGER touch_lesson_progress_updated_at_trigger
BEFORE UPDATE ON public.lesson_progress
FOR EACH ROW
EXECUTE FUNCTION public.touch_lesson_progress_updated_at();

COMMIT;
