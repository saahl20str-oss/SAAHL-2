-- Require a verified second authentication factor for every policy/RPC
-- that relies on the shared admin authorization helper.
CREATE OR REPLACE FUNCTION public.is_saahl_admin()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path TO ''
AS $function$
  SELECT
    COALESCE((SELECT auth.jwt() ->> 'aal') = 'aal2', false)
    AND EXISTS (
      SELECT 1
      FROM public.profiles AS p
      WHERE p.id = (SELECT auth.uid())
        AND upper(trim(p.role)) = 'ADMIN'
    );
$function$;
