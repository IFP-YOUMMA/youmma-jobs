-- ═══════════════════════════════════════════════════════════════════════════
-- YOUMMA CENTER — Prospection terrain (prospects = yc_contacts, type 'prospect')
-- ═══════════════════════════════════════════════════════════════════════════
-- ⚠️ À exécuter manuellement dans le SQL Editor de Supabase, après relecture.
--
--   1. yc_contacts.type   : ajoute la valeur 'prospect'.
--      yc_contacts.source : ajoute la valeur 'prospection'.
--      Les contraintes CHECK actuelles sont retrouvées dynamiquement
--      (pg_constraint), supprimées puis recréées avec les valeurs existantes
--      + les nouvelles. Aucune donnée n'est modifiée.
--   2. Nouvelles colonnes de prospection (ADD COLUMN IF NOT EXISTS).
--      prospecte_par_id prend le MÊME TYPE que yc_agents.id, lu dans la base
--      (aucune clé étrangère).
--   3. Index (type, prospect_statut).
--   4. RLS désactivée de nouveau par précaution, vérification, rechargement
--      du cache de l'API.
--
-- Valeurs par défaut sans « remplissage » des contacts existants :
-- prospect_statut et prospecte_le sont ajoutées SANS défaut, puis le défaut
-- est posé. Les contacts existants (clients, apprenants…) gardent donc NULL
-- au lieu de recevoir « à rappeler » et la date du jour ; seules les
-- nouvelles lignes reçoivent le défaut. accord_whatsapp, NOT NULL, vaut
-- false pour tout le monde (aucun accord présumé).
--
-- Idempotent : peut être relancé sans effet de bord. Aucune suppression de
-- données.
-- ═══════════════════════════════════════════════════════════════════════════

BEGIN;

-- ─── 1. Contraintes CHECK de type et source (retrouvées dynamiquement) ─────
DO $$
DECLARE
  r record;
BEGIN
  -- Supprime toute contrainte CHECK qui porte sur la colonne « type ».
  FOR r IN
    SELECT con.conname
    FROM pg_constraint con
    JOIN pg_attribute att ON att.attrelid = con.conrelid AND att.attnum = ANY (con.conkey)
    WHERE con.conrelid = 'public.yc_contacts'::regclass
      AND con.contype = 'c'
      AND att.attname = 'type'
  LOOP
    EXECUTE format('ALTER TABLE public.yc_contacts DROP CONSTRAINT %I', r.conname);
  END LOOP;

  -- Même chose pour la colonne « source ».
  FOR r IN
    SELECT con.conname
    FROM pg_constraint con
    JOIN pg_attribute att ON att.attrelid = con.conrelid AND att.attnum = ANY (con.conkey)
    WHERE con.conrelid = 'public.yc_contacts'::regclass
      AND con.contype = 'c'
      AND att.attname = 'source'
  LOOP
    EXECUTE format('ALTER TABLE public.yc_contacts DROP CONSTRAINT %I', r.conname);
  END LOOP;
END $$;

ALTER TABLE public.yc_contacts
  ADD CONSTRAINT yc_contacts_type_check
  CHECK (type IN ('client', 'apprenant', 'ecole', 'entreprise', 'autre', 'prospect'));

ALTER TABLE public.yc_contacts
  ADD CONSTRAINT yc_contacts_source_check
  CHECK (source IN ('auto', 'manuel', 'import', 'prospection'));

-- ─── 2. Colonnes de prospection ────────────────────────────────────────────
ALTER TABLE public.yc_contacts
  ADD COLUMN IF NOT EXISTS prospect_statut text
    CHECK (prospect_statut IN ('a_rappeler', 'interesse', 'devis_envoye', 'converti', 'pas_interesse')),
  -- Catégorie saisie sur le terrain (le type reste 'prospect' jusqu'à la
  -- conversion : personne → client, ecole → ecole, entreprise → entreprise,
  -- autre → autre, ou apprenant si le prospect vient d'une formation).
  -- Ajoutée directement en base le 18/12/2026, reportée ici pour que le
  -- dépôt corresponde à la base.
  ADD COLUMN IF NOT EXISTS prospect_categorie text
    CHECK (prospect_categorie IN ('personne', 'ecole', 'entreprise', 'autre')),
  ADD COLUMN IF NOT EXISTS zone            text,
  ADD COLUMN IF NOT EXISTS besoin          text,
  ADD COLUMN IF NOT EXISTS relance_le      date,
  ADD COLUMN IF NOT EXISTS prospecte_par   text,
  ADD COLUMN IF NOT EXISTS prospecte_le    timestamptz,
  ADD COLUMN IF NOT EXISTS accord_whatsapp boolean NOT NULL DEFAULT false;

-- Défauts posés après coup : seules les NOUVELLES lignes les reçoivent.
ALTER TABLE public.yc_contacts ALTER COLUMN prospect_statut SET DEFAULT 'a_rappeler';
ALTER TABLE public.yc_contacts ALTER COLUMN prospecte_le    SET DEFAULT now();

-- prospecte_par_id : même type que yc_agents.id (lu dans la base), sans clé étrangère.
DO $$
DECLARE
  type_id text;
BEGIN
  SELECT format_type(att.atttypid, att.atttypmod) INTO type_id
  FROM pg_attribute att
  WHERE att.attrelid = 'public.yc_agents'::regclass
    AND att.attname = 'id'
    AND NOT att.attisdropped;
  IF type_id IS NULL THEN
    RAISE EXCEPTION 'Colonne yc_agents.id introuvable : impossible de déterminer le type de prospecte_par_id.';
  END IF;
  EXECUTE format('ALTER TABLE public.yc_contacts ADD COLUMN IF NOT EXISTS prospecte_par_id %s', type_id);
END $$;

-- ─── 3. Index ──────────────────────────────────────────────────────────────
CREATE INDEX IF NOT EXISTS yc_contacts_type_prospect_statut_idx
  ON public.yc_contacts (type, prospect_statut);

COMMIT;

-- ─── 4. RLS désactivée (par précaution : Supabase l'a déjà réactivée
--        automatiquement sur ce projet) ───────────────────────────────────────
ALTER TABLE public.yc_contacts DISABLE ROW LEVEL SECURITY;

-- Recharger le cache de schéma de l'API.
NOTIFY pgrst, 'reload schema';

-- ═══════════════════════════════════════════════════════════════════════════
-- VÉRIFICATIONS (à lancer après l'exécution)
--
-- a) Colonnes ajoutées : doit renvoyer 9 lignes.
--   SELECT column_name, data_type, column_default, is_nullable
--   FROM information_schema.columns
--   WHERE table_schema = 'public' AND table_name = 'yc_contacts'
--     AND column_name IN ('prospect_statut', 'prospect_categorie', 'zone', 'besoin', 'relance_le',
--                         'prospecte_par', 'prospecte_par_id', 'prospecte_le',
--                         'accord_whatsapp')
--   ORDER BY column_name;
--
-- b) Contraintes : doit montrer 'prospect' et 'prospection' dans les listes.
--   SELECT conname, pg_get_constraintdef(oid)
--   FROM pg_constraint
--   WHERE conrelid = 'public.yc_contacts'::regclass AND contype = 'c'
--   ORDER BY conname;
--
-- c) RLS : doit renvoyer rls_active = false.
--   SELECT relname, relrowsecurity AS rls_active
--   FROM pg_class
--   WHERE oid = 'public.yc_contacts'::regclass;
-- ═══════════════════════════════════════════════════════════════════════════
