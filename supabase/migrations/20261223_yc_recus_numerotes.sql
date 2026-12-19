-- ═══════════════════════════════════════════════════════════════════════════
-- YOUMMA CENTER — Reçus de formation numérotés une seule fois, en base
-- ═══════════════════════════════════════════════════════════════════════════
-- ⚠️ À exécuter manuellement dans le SQL Editor de Supabase, après relecture.
--
-- Chaque versement de formation (ligne yc_caisse liée à un apprenant) reçoit
-- son numéro REC-ANNÉE-NNNN UNE SEULE FOIS, à l'insertion, par un trigger.
-- La réimpression relit ce numéro : plus jamais de nouveau numéro.
--
--   1. yc_caisse : apprenant_id (même type que yc_apprenants.id, sans clé
--      étrangère) et numero_recu (unique quand renseigné).
--      AUCUNE ligne existante n'est modifiée : pas de numéro rétroactif.
--   2. yc_prochain_numero_recu(annee) : compteur atomique.
--   3. Trigger BEFORE INSERT : n'agit que si apprenant_id est renseigné ; en
--      cas d'erreur, numero_recu reste NULL (WARNING) et l'écriture de caisse
--      se fait quand même : le paiement n'échoue jamais à cause du numéro.
--
-- Les lignes de caisse sans apprenant_id (tâches, caisse manuelle, RPC yc_*)
-- ne sont pas concernées. La RLS de yc_caisse n'est pas modifiée.
-- Idempotent, aucune suppression de données.
-- ═══════════════════════════════════════════════════════════════════════════

BEGIN;

-- ─── 1. Colonnes ───────────────────────────────────────────────────────────
ALTER TABLE public.yc_caisse ADD COLUMN IF NOT EXISTS numero_recu text;

DO $$
DECLARE
  type_id text;
BEGIN
  SELECT format_type(att.atttypid, att.atttypmod) INTO type_id
  FROM pg_attribute att
  WHERE att.attrelid = 'public.yc_apprenants'::regclass
    AND att.attname = 'id'
    AND NOT att.attisdropped;
  IF type_id IS NULL THEN
    RAISE EXCEPTION 'Colonne yc_apprenants.id introuvable : impossible de déterminer le type de apprenant_id.';
  END IF;
  EXECUTE format('ALTER TABLE public.yc_caisse ADD COLUMN IF NOT EXISTS apprenant_id %s', type_id);
END $$;

CREATE UNIQUE INDEX IF NOT EXISTS yc_caisse_numero_recu_uniq
  ON public.yc_caisse (numero_recu)
  WHERE numero_recu IS NOT NULL;

CREATE INDEX IF NOT EXISTS yc_caisse_apprenant_idx
  ON public.yc_caisse (apprenant_id);

-- ─── 2. Compteur atomique ──────────────────────────────────────────────────
-- Deux clés de yc_parametres par année :
--   dernier_rec_numero_<ANNÉE>          compteur historique, que l'ancien code
--                                       du navigateur lisait et écrivait ;
--   dernier_rec_numero_serveur_<ANNÉE>  dernier numéro attribué par la base.
--
-- Première utilisation d'une année (clé serveur absente) : on repart de la
-- valeur actuelle du compteur historique + une MARGE DE SÉCURITÉ DE 20, car
-- des numéros ont pu être imprimés sur papier avec un PARAMS périmé sans que
-- le compteur en garde la trace.
-- ⚠️ ON ACCEPTE DONC UN TROU DANS LA NUMÉROTATION (jusqu'à 20 numéros jamais
-- attribués) : c'est le prix pour ne jamais réutiliser un numéro déjà remis.
--
-- Ensuite : numéro = GREATEST(clé serveur, compteur historique) + 1. Le
-- compteur ne recule donc jamais, même si un ancien onglet resté ouvert
-- réécrit une valeur plus basse dans le compteur historique.
-- Le SELECT ... FOR UPDATE verrouille la ligne du compteur : deux versements
-- simultanés ne peuvent pas obtenir le même numéro.
CREATE OR REPLACE FUNCTION public.yc_prochain_numero_recu(p_annee text)
RETURNS text
LANGUAGE plpgsql
AS $$
DECLARE
  v_cle_compteur text := 'dernier_rec_numero_' || p_annee;
  v_cle_serveur  text := 'dernier_rec_numero_serveur_' || p_annee;
  v_marge        constant bigint := 20;
  v_txt          text;
  v_compteur     bigint;
  v_serveur      bigint;
  v_n            bigint;
BEGIN
  INSERT INTO public.yc_parametres (cle, valeur) VALUES (v_cle_compteur, '0')
  ON CONFLICT (cle) DO NOTHING;

  SELECT valeur INTO v_txt FROM public.yc_parametres WHERE cle = v_cle_compteur FOR UPDATE;
  v_compteur := CASE WHEN trim(coalesce(v_txt, '')) ~ '^\d+$' THEN trim(v_txt)::bigint ELSE 0 END;

  SELECT valeur INTO v_txt FROM public.yc_parametres WHERE cle = v_cle_serveur;
  IF NOT FOUND THEN
    v_n := v_compteur + v_marge + 1;                       -- première utilisation de l'année
  ELSE
    v_serveur := CASE WHEN trim(coalesce(v_txt, '')) ~ '^\d+$' THEN trim(v_txt)::bigint ELSE 0 END;
    v_n := GREATEST(v_serveur, v_compteur) + 1;
  END IF;

  INSERT INTO public.yc_parametres (cle, valeur) VALUES (v_cle_serveur, v_n::text)
  ON CONFLICT (cle) DO UPDATE SET valeur = EXCLUDED.valeur;
  -- Le compteur historique suit (v_n est toujours supérieur à v_compteur).
  UPDATE public.yc_parametres SET valeur = v_n::text WHERE cle = v_cle_compteur;

  -- Au moins 4 chiffres, sans jamais tronquer au-delà de 9999.
  RETURN 'REC-' || p_annee || '-' || lpad(v_n::text, GREATEST(4, length(v_n::text)), '0');
END $$;

-- ─── 3. Trigger : numéro attribué à l'insertion du versement ───────────────
CREATE OR REPLACE FUNCTION public.yc_attribuer_numero_recu()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
  IF NEW.apprenant_id IS NOT NULL AND NEW.numero_recu IS NULL THEN
    BEGIN
      NEW.numero_recu := public.yc_prochain_numero_recu(to_char(now(), 'YYYY'));
    EXCEPTION WHEN OTHERS THEN
      -- Jamais d'échec du paiement à cause du numéro : la ligne de caisse est
      -- enregistrée sans numéro, l'application prévient l'utilisateur.
      NEW.numero_recu := NULL;
      RAISE WARNING 'yc_attribuer_numero_recu : numéro de reçu non attribué (%)', SQLERRM;
    END;
  END IF;
  RETURN NEW;
END $$;

DROP TRIGGER IF EXISTS yc_caisse_numero_recu ON public.yc_caisse;
CREATE TRIGGER yc_caisse_numero_recu
  BEFORE INSERT ON public.yc_caisse
  FOR EACH ROW EXECUTE FUNCTION public.yc_attribuer_numero_recu();

COMMIT;

-- RLS de yc_caisse : non modifiée par ce script.
NOTIFY pgrst, 'reload schema';

-- ═══════════════════════════════════════════════════════════════════════════
-- VÉRIFICATIONS
--
-- a) Colonnes ajoutées : 2 lignes.
--   SELECT column_name, data_type FROM information_schema.columns
--   WHERE table_schema = 'public' AND table_name = 'yc_caisse'
--     AND column_name IN ('apprenant_id', 'numero_recu') ORDER BY column_name;
--
-- b) RLS de yc_caisse inchangée (même valeur qu'avant le script, false comme
--    les autres tables yc_) :
--   SELECT relname, relrowsecurity AS rls_active FROM pg_class
--   WHERE oid = 'public.yc_caisse'::regclass;
--
-- c) Fonctions et trigger présents : 2 lignes puis 1 ligne.
--   SELECT proname FROM pg_proc
--   WHERE proname IN ('yc_prochain_numero_recu', 'yc_attribuer_numero_recu');
--   SELECT tgname, tgenabled FROM pg_trigger
--   WHERE tgrelid = 'public.yc_caisse'::regclass AND tgname = 'yc_caisse_numero_recu';
--
-- d) Aucune ligne existante numérotée ni rattachée : 0 | 0.
--   SELECT count(*) FILTER (WHERE numero_recu IS NOT NULL) AS avec_numero,
--          count(*) FILTER (WHERE apprenant_id IS NOT NULL) AS avec_apprenant
--   FROM public.yc_caisse;
--
-- e) Test à blanc du compteur : simple lecture, n'écrit RIEN (ni caisse, ni
--    compteur). Affiche le compteur actuel et le premier numéro que le
--    trigger attribuera (compteur + 21 la première fois, à cause de la marge).
--   SELECT c.valeur AS compteur_actuel, s.valeur AS dernier_serveur,
--          'REC-' || a.y || '-' || lpad(k.n::text, GREATEST(4, length(k.n::text)), '0') AS prochain_numero
--   FROM (SELECT to_char(now(), 'YYYY') AS y) a
--   LEFT JOIN public.yc_parametres c ON c.cle = 'dernier_rec_numero_' || a.y
--   LEFT JOIN public.yc_parametres s ON s.cle = 'dernier_rec_numero_serveur_' || a.y
--   CROSS JOIN LATERAL (SELECT CASE
--       WHEN s.valeur IS NULL THEN coalesce(nullif(trim(c.valeur), '')::bigint, 0) + 21
--       ELSE GREATEST(s.valeur::bigint, coalesce(nullif(trim(c.valeur), '')::bigint, 0)) + 1
--     END AS n) k;
-- ═══════════════════════════════════════════════════════════════════════════
