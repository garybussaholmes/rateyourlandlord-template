-- =====================================================================
-- Migration 001: close database access-rule gaps
-- =====================================================================
-- For projects set up with an earlier init.sql. New projects get these
-- changes from init.sql and don't need this file.
--
-- Run this once in Supabase: SQL Editor -> New query -> paste -> Run.
-- Supabase warns that the query is "destructive" because it replaces old
-- rules; that is expected. It is safe to run more than once, and it does
-- not need a website redeploy.
--
-- What it changes:
--   1. Admin status was matched by email address alone. If "Confirm email"
--      was ever off, anyone could sign up with an admin's address and become
--      an admin. Admins are now linked to a specific account (user_id).
--   2. Anyone could read the list of admin email addresses.
--   3. Signed-in users could add a landlord already marked "approved".
--   4. Visitors who weren't signed in could post reviews, and anyone could
--      post a review already marked deleted. Only signed-in users can now
--      post, as themselves.
--   5. Users editing their own review could move it to another landlord.
--      (Changing its owner or deleted state was already blocked; the new
--      rule keeps it that way.)
--   6. Admins could not delete, restore or approve reviews (no update rule).
--   7. Helper functions had no fixed search_path.
--
-- Not changed: how reviews' verification_status and created_by_student
-- are set.
--
-- AFTER RUNNING: the last query lists your admins. Every admin should show
-- linked = true. An admin showing false has not created and confirmed an
-- account yet; see "Adding an admin" at the bottom of this file.
-- =====================================================================

BEGIN;

-- ---------------------------------------------------------------------
-- 1. Link admins to accounts instead of trusting a typed email address
-- ---------------------------------------------------------------------
ALTER TABLE public.admins
  ADD COLUMN IF NOT EXISTS user_id uuid UNIQUE REFERENCES auth.users(id) ON DELETE SET NULL;

-- Link existing admin rows to the confirmed account with the same email.
UPDATE public.admins a
SET user_id = u.id
FROM auth.users u
WHERE a.user_id IS NULL
  AND lower(u.email) = lower(a.email)
  AND u.email_confirmed_at IS NOT NULL;

CREATE OR REPLACE FUNCTION public.is_admin()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.admins
    WHERE user_id IS NOT NULL
      AND user_id = auth.uid()
  );
$$;

-- ---------------------------------------------------------------------
-- 2. Stop publishing the admin list
-- ---------------------------------------------------------------------
-- Each admin can see only their own row, which is how the website checks
-- admin status. Nobody else can read the table through the website's key.
DROP POLICY IF EXISTS "Anyone can view admins" ON public.admins;
DROP POLICY IF EXISTS "Admins can see their own admin row" ON public.admins;
CREATE POLICY "Admins can see their own admin row" ON public.admins
  FOR SELECT TO authenticated
  USING (user_id IS NOT NULL AND user_id = auth.uid());

-- ---------------------------------------------------------------------
-- 3. New landlords start as "pending" unless an admin adds them
-- ---------------------------------------------------------------------
DROP POLICY IF EXISTS "Authenticated users can insert landlords" ON public.landlords;
DROP POLICY IF EXISTS "Signed-in users can suggest landlords" ON public.landlords;
CREATE POLICY "Signed-in users can suggest landlords" ON public.landlords
  FOR INSERT TO authenticated
  WITH CHECK (
    public.is_admin()
    OR (status = 'pending' AND is_deleted = false)
  );

-- ---------------------------------------------------------------------
-- 4. Reviews: signed-in users post as themselves; admins moderate
-- ---------------------------------------------------------------------
DROP POLICY IF EXISTS "Anyone can insert reviews" ON public.reviews;
DROP POLICY IF EXISTS "Signed-in users can add their own reviews" ON public.reviews;
CREATE POLICY "Signed-in users can add their own reviews" ON public.reviews
  FOR INSERT TO authenticated
  WITH CHECK (
    user_id = auth.uid()
    AND is_deleted = false
  );

DROP POLICY IF EXISTS "Users can update own reviews" ON public.reviews;
CREATE POLICY "Users can update own reviews" ON public.reviews
  FOR UPDATE TO authenticated
  USING (user_id = auth.uid())
  WITH CHECK (user_id = auth.uid());

DROP POLICY IF EXISTS "Admins can update reviews" ON public.reviews;
CREATE POLICY "Admins can update reviews" ON public.reviews
  FOR UPDATE TO authenticated
  USING (public.is_admin())
  WITH CHECK (public.is_admin());

-- Fields a user editing their own review must not change. This applies
-- only to requests made through the website's key; the SQL Editor and
-- Table Editor are unaffected so staff can still fix data by hand.
CREATE OR REPLACE FUNCTION public.guard_review_fields()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF coalesce(auth.jwt() ->> 'role', '') NOT IN ('anon', 'authenticated') THEN
    RETURN NEW;
  END IF;

  NEW.created_at := OLD.created_at;

  -- Only admins can delete, restore or move a review.
  IF NOT public.is_admin() THEN
    NEW.user_id := OLD.user_id;
    NEW.landlord_id := OLD.landlord_id;
    NEW.is_deleted := OLD.is_deleted;
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trigger_guard_review_fields ON public.reviews;
CREATE TRIGGER trigger_guard_review_fields
  BEFORE UPDATE ON public.reviews
  FOR EACH ROW
  EXECUTE FUNCTION public.guard_review_fields();

-- ---------------------------------------------------------------------
-- 5. Pin search_path on the remaining helper (Supabase linter warning)
-- ---------------------------------------------------------------------
ALTER FUNCTION public.handle_updated_at() SET search_path = '';

COMMIT;

-- ---------------------------------------------------------------------
-- Check: every admin should show linked = true
-- ---------------------------------------------------------------------
SELECT email, user_id IS NOT NULL AS linked
FROM public.admins
ORDER BY email;

-- =====================================================================
-- Adding an admin later
-- =====================================================================
-- 1. The person signs up on the website and clicks the confirmation email.
-- 2. Check in Authentication -> Users that the account is really theirs.
-- 3. Run this, with their email address:
--
--   INSERT INTO public.admins (email, user_id)
--   SELECT u.email, u.id FROM auth.users u
--   WHERE lower(u.email) = lower('new.admin@example.com')
--     AND u.email_confirmed_at IS NOT NULL
--   ON CONFLICT (email) DO UPDATE SET user_id = EXCLUDED.user_id;
--
-- Removing an admin:
--
--   DELETE FROM public.admins WHERE lower(email) = lower('old.admin@example.com');
-- =====================================================================
