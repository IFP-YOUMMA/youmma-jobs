-- ═══════════════════════════════════════════════════════════════════════════
-- YOUMMA CENTER — Contacts & Campagnes (module réservé au gérant)
-- ═══════════════════════════════════════════════════════════════════════════
-- ⚠️ À exécuter manuellement dans le SQL Editor de Supabase, après relecture.
--
--   yc_contacts          : carnet de contacts (clients, apprenants, écoles,
--                          entreprises…), alimenté à la main, par import CSV
--                          ou automatiquement depuis l'activité (source).
--   yc_campagnes         : une campagne WhatsApp préparée par le gérant.
--   yc_campagnes_envois  : un destinataire d'une campagne et son statut
--                          (a_envoyer / envoye / ignore). Aucun envoi
--                          automatique : le gérant clique sur chaque envoi.
--
-- Idempotent : CREATE TABLE / INDEX IF NOT EXISTS, aucune suppression,
-- aucune table existante modifiée.
-- RLS désactivée, comme les autres tables yc_ (accès par la clé anon ; les
-- droits « gérant » sont appliqués dans l'application uniquement).
-- ═══════════════════════════════════════════════════════════════════════════

BEGIN;

-- ─── Contacts ──────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS yc_contacts (
  id                 uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  nom                text NOT NULL,
  telephone          text,                         -- tel que saisi
  telephone_norm     text,                         -- chiffres seuls, 224XXXXXXXXX
  type               text NOT NULL DEFAULT 'client'
                     CHECK (type IN ('client', 'apprenant', 'ecole', 'entreprise', 'autre')),
  source             text NOT NULL DEFAULT 'manuel'
                     CHECK (source IN ('auto', 'manuel', 'import')),
  ne_plus_contacter  boolean NOT NULL DEFAULT false,
  notes              text,
  cree_le            timestamptz DEFAULT now(),
  mis_a_jour         timestamptz DEFAULT now()
);

-- Un même numéro normalisé ne peut appartenir qu'à un seul contact.
CREATE UNIQUE INDEX IF NOT EXISTS yc_contacts_telephone_norm_uniq
  ON yc_contacts (telephone_norm)
  WHERE telephone_norm IS NOT NULL;

-- ─── Campagnes ─────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS yc_campagnes (
  id                uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  titre             text,
  message           text NOT NULL,
  canal             text DEFAULT 'whatsapp',
  segment           text,
  nb_destinataires  integer DEFAULT 0,
  cree_par          text,
  cree_le           timestamptz DEFAULT now()
);

-- ─── Destinataires d'une campagne ──────────────────────────────────────────
CREATE TABLE IF NOT EXISTS yc_campagnes_envois (
  id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  campagne_id  uuid REFERENCES yc_campagnes(id) ON DELETE CASCADE,
  contact_id   uuid REFERENCES yc_contacts(id) ON DELETE CASCADE,
  statut       text NOT NULL DEFAULT 'a_envoyer'
               CHECK (statut IN ('a_envoyer', 'envoye', 'ignore')),
  envoye_le    timestamptz
);

-- Lecture rapide des destinataires d'une campagne, et pas deux fois le même
-- contact dans une même campagne.
CREATE INDEX IF NOT EXISTS yc_campagnes_envois_campagne_idx
  ON yc_campagnes_envois (campagne_id);
CREATE UNIQUE INDEX IF NOT EXISTS yc_campagnes_envois_campagne_contact_uniq
  ON yc_campagnes_envois (campagne_id, contact_id);

-- ─── RLS désactivée, comme les autres tables yc_ ───────────────────────────
-- ⚠️ Sur ce projet, Supabase réactive automatiquement le RLS des nouvelles
-- tables. Constaté le 17/12/2026 : il a fallu relancer ces trois ALTER TABLE
-- séparément, après le COMMIT. Toujours vérifier avec la requête finale.
ALTER TABLE yc_contacts          DISABLE ROW LEVEL SECURITY;
ALTER TABLE yc_campagnes         DISABLE ROW LEVEL SECURITY;
ALTER TABLE yc_campagnes_envois  DISABLE ROW LEVEL SECURITY;

-- Accès par l'API (clé anon), comme les autres tables yc_. Sans effet si ces
-- droits sont déjà accordés par défaut sur le schéma public.
GRANT SELECT, INSERT, UPDATE, DELETE ON yc_contacts, yc_campagnes, yc_campagnes_envois
  TO anon, authenticated;

COMMIT;

-- Recharger le cache de schéma de l'API.
NOTIFY pgrst, 'reload schema';

-- ═══════════════════════════════════════════════════════════════════════════
-- VÉRIFICATION (doit renvoyer 3 lignes, rls_active = false pour chacune)
--   SELECT c.relname AS table_name, c.relrowsecurity AS rls_active
--   FROM pg_class c
--   JOIN pg_namespace n ON n.oid = c.relnamespace
--   WHERE n.nspname = 'public'
--     AND c.relname IN ('yc_contacts', 'yc_campagnes', 'yc_campagnes_envois')
--   ORDER BY c.relname;
-- ═══════════════════════════════════════════════════════════════════════════
