-- ═══════════════════════════════════════════════════════════════════════════
-- YOUMMA CENTER — Formations à deux tarifs + textes de la « Fiche
-- d'information » (remplace le catalogue des formations)
-- ═══════════════════════════════════════════════════════════════════════════
-- ⚠️ À exécuter manuellement dans le SQL Editor de Supabase, après relecture.
--
-- 1. yc_formations : colonnes de l'accompagnement personnalisé (individuel)
--    et de la durée. Rien d'existant n'est modifié :
--      - le tarif groupe reste prix_total (les formations existantes le
--        gardent tel quel) ;
--      - date_debut et nb_places_max existent déjà : non recréées (le
--        « nombre de places » de la fiche = nb_places_max).
-- 2. yc_parametres (clé / valeur, déjà utilisée par l'application) : textes
--    modifiables de la fiche, insérés SEULEMENT s'ils sont absents.
--    Aucune nouvelle table : la RLS des tables existantes n'est pas touchée.
--
-- Idempotent, aucune suppression.
-- ═══════════════════════════════════════════════════════════════════════════

BEGIN;

-- ─── 1. Formations : accompagnement personnalisé et durée ──────────────────
ALTER TABLE public.yc_formations
  ADD COLUMN IF NOT EXISTS tarif_individuel  bigint,                        -- GNF, NULL si non proposé
  ADD COLUMN IF NOT EXISTS heures_individuel integer,                       -- volume d'heures
  ADD COLUMN IF NOT EXISTS individuel_actif  boolean NOT NULL DEFAULT false, -- « Proposer en accompagnement personnalisé »
  ADD COLUMN IF NOT EXISTS a_partir_de       boolean NOT NULL DEFAULT false, -- afficher « À partir de X GNF »
  -- Durée de la formation en groupe, en mois. Aujourd'hui elle n'est pas
  -- stockée : le catalogue la déduit du premier apprenant inscrit. NULL pour
  -- les formations existantes : la fiche garde alors l'ancien calcul.
  ADD COLUMN IF NOT EXISTS duree_mois        integer;

-- ─── 2. Textes modifiables de la fiche d'information ───────────────────────
INSERT INTO public.yc_parametres (cle, valeur) VALUES
  ('fiche_bandeau',
   '1 800+ apprenants formés depuis 2023 · 11 filières · Attestation IFP YOUMMA · Reçu numéroté à chaque paiement'),
  ('fiche_commentaire',
   'Vous êtes entrepreneur et vous voulez aller plus vite ? Avec l''accompagnement personnalisé, vous travaillez en tête-à-tête avec un formateur dédié, sur votre propre projet et à votre rythme. Le programme est construit à partir de votre activité, après un entretien de diagnostic.'),
  -- Une ligne par point (séparées par un retour à la ligne).
  ('fiche_conditions',
   E'50 % avant le début de la formation, le solde à partir de la mi-parcours\nPaiement en espèces ou par Orange Money, avec reçu\nPrésence minimale de 95 %\nAttestation de fin de formation après l''évaluation finale'),
  ('fiche_seuil_dernieres_places', '3')
ON CONFLICT (cle) DO NOTHING;

COMMIT;

-- Recharger le cache de schéma de l'API.
NOTIFY pgrst, 'reload schema';

-- ═══════════════════════════════════════════════════════════════════════════
-- VÉRIFICATIONS
--
-- a) Colonnes ajoutées à yc_formations : doit renvoyer 5 lignes.
--   SELECT column_name, data_type, column_default, is_nullable
--   FROM information_schema.columns
--   WHERE table_schema = 'public' AND table_name = 'yc_formations'
--     AND column_name IN ('tarif_individuel', 'heures_individuel', 'individuel_actif',
--                         'a_partir_de', 'duree_mois')
--   ORDER BY column_name;
--
-- b) Colonnes existantes réutilisées (doivent exister) : 3 lignes.
--   SELECT column_name, data_type FROM information_schema.columns
--   WHERE table_schema = 'public' AND table_name = 'yc_formations'
--     AND column_name IN ('prix_total', 'date_debut', 'nb_places_max');
--
-- c) Textes de la fiche : 4 lignes.
--   SELECT cle, valeur FROM public.yc_parametres WHERE cle LIKE 'fiche_%' ORDER BY cle;
--
-- d) Les formations existantes gardent leur tarif groupe : prix_total inchangé.
--   SELECT intitule, prix_total, individuel_actif, tarif_individuel FROM public.yc_formations ORDER BY intitule;
--
-- e) RLS des tables utilisées : inchangée (désactivée, comme les autres yc_).
--   SELECT relname, relrowsecurity AS rls_active FROM pg_class
--   WHERE oid IN ('public.yc_formations'::regclass, 'public.yc_parametres'::regclass);
-- ═══════════════════════════════════════════════════════════════════════════
