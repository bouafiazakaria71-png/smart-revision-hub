-- Explicit least-privilege grants for the platform's exposed tables.
-- Apply after supabase-quiz-security-upgrade.sql and supabase-progress-activity-trigger.sql.
BEGIN;

-- Profiles are private to the signed-in owner and the verified administrator.
REVOKE ALL PRIVILEGES ON TABLE public.profiles FROM anon, authenticated;
GRANT SELECT, UPDATE ON TABLE public.profiles TO authenticated;

-- Public can read only the non-secret resource metadata and links.
-- The legacy JSON questions column is deliberately excluded.
REVOKE ALL PRIVILEGES ON TABLE public.study_resources FROM anon, authenticated;
GRANT SELECT (
  id, title, subject, level, stream, kind, description,
  file_url, video_url, created_by, created_at
) ON TABLE public.study_resources TO anon, authenticated;
GRANT INSERT, UPDATE, DELETE ON TABLE public.study_resources TO authenticated;

-- Question rows are readable/writable only by signed-in administrators under RLS.
REVOKE ALL PRIVILEGES ON TABLE public.study_questions FROM anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.study_questions TO authenticated;

-- Students can read their own progress and mark review completion only.
-- Score columns are writable exclusively by the server-side grading function.
REVOKE ALL PRIVILEGES ON TABLE public.lesson_progress FROM anon, authenticated;
GRANT SELECT ON TABLE public.lesson_progress TO authenticated;
GRANT INSERT (user_id, resource_id, reviewed_at) ON TABLE public.lesson_progress TO authenticated;
GRANT UPDATE (reviewed_at) ON TABLE public.lesson_progress TO authenticated;

-- The daily AI quota is private to the current user and consumed by a server RPC.
REVOKE ALL PRIVILEGES ON TABLE public.ai_usage_daily FROM anon, authenticated;
GRANT SELECT, INSERT, UPDATE ON TABLE public.ai_usage_daily TO authenticated;

-- Trigger-only helpers must not be callable directly as PostgREST RPCs.
REVOKE ALL ON FUNCTION public.handle_new_user() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.rls_auto_enable() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.consume_ai_daily_limit() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.protect_profile_role() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.sync_profile_email() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.guard_ai_usage_daily() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.touch_lesson_progress_updated_at() FROM PUBLIC, anon, authenticated;

-- Cover the resource creator foreign key for admin maintenance and cleanup.
CREATE INDEX IF NOT EXISTS study_resources_created_by_idx
  ON public.study_resources(created_by);

COMMIT;
