-- Secure student profile updates while allowing students to save their own study path.
-- Keep profile reads available to signed-in users; RLS still limits rows to self/admin.
REVOKE ALL PRIVILEGES ON TABLE public.profiles FROM anon, authenticated;
GRANT SELECT ON TABLE public.profiles TO authenticated;
GRANT UPDATE (full_name, level, stream, updated_at) ON TABLE public.profiles TO authenticated;

-- Defense in depth: even if broader UPDATE grants are added later, students
-- must never be able to change their own role.
CREATE OR REPLACE FUNCTION private.guard_profile_role_changes()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $function$
BEGIN
  IF NEW.role IS DISTINCT FROM OLD.role
     AND NOT (SELECT private.is_admin()) THEN
    RAISE EXCEPTION 'Only an administrator can change account roles.'
      USING ERRCODE = '42501';
  END IF;

  RETURN NEW;
END;
$function$;

DROP TRIGGER IF EXISTS profiles_role_guard ON public.profiles;
CREATE TRIGGER profiles_role_guard
BEFORE UPDATE OF role ON public.profiles
FOR EACH ROW
EXECUTE FUNCTION private.guard_profile_role_changes();