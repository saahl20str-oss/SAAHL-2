-- Restore password-only admin login while keeping all admin RLS and
-- SECURITY DEFINER role checks in place. MFA is no longer required by this helper.
CREATE OR REPLACE FUNCTION public.is_saahl_admin()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path TO ''
AS $function$
  SELECT EXISTS (
    SELECT 1
    FROM public.profiles AS p
    WHERE p.id = (SELECT auth.uid())
      AND upper(trim(p.role)) = 'ADMIN'
  );
$function$;
