-- ═══════════════════════════════════════════════════════════════════════════
-- YOUMMA CENTER — Présences des formations (feuille papier signée + saisie)
-- ═══════════════════════════════════════════════════════════════════════════
-- ⚠️ À exécuter manuellement dans le SQL Editor de Supabase, après relecture.
--
-- Nouveau système INDÉPENDANT de l'ancien : le bouton « Présence »,
-- yc_apprenants.nb_presences et l'avancement du statut ne sont pas touchés.
-- Aucune table existante n'est modifiée, aucune donnée existante changée.
--
--   yc_presences          une présence (present / absent) par apprenant et par
--                         date de séance ; « non saisi » = pas de ligne.
--   yc_seances            état d'une séance : annulée (motif), clôturée (saisie
--                         terminée). Seules les séances clôturées et non
--                         annulées comptent dans le taux.
--   yc_feuilles_presence  référence PRES-ANNÉE-MM-NNN d'une feuille (formation
--                         + mois), attribuée UNE SEULE FOIS à la première
--                         impression, réutilisée ensuite.
--
--   yc_prochain_numero_presence(periode)   compteur atomique par mois
--                         (clé dernier_pres_numero_AAAAMM de yc_parametres,
--                         verrou de ligne, comme yc_prochain_numero_dossier).
--   yc_obtenir_feuille_presence(formation, periode, edite_par)
--                         renvoie la référence existante, ou l'attribue et
--                         l'enregistre si c'est la première impression ; un
--                         verrou évite deux références pour la même feuille
--                         (deux impressions simultanées) et tout trou inutile.
--
-- formation_id / apprenant_id : même type que yc_formations.id et
-- yc_apprenants.id (lu dans la base), sans clé étrangère.
-- RLS désactivée comme les autres tables yc_. Idempotent, aucune suppression.
-- ═══════════════════════════════════════════════════════════════════════════

BEGIN;

-- ─── Tables ────────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS public.yc_presences (
  id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  date_seance  date NOT NULL,
  statut       text NOT NULL CHECK (statut IN ('present', 'absent')),
  saisi_par    text,
  saisi_le     timestamptz DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.yc_seances (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  date_seance   date NOT NULL,
  annulee       boolean NOT NULL DEFAULT false,
  motif         text,
  cloturee      boolean NOT NULL DEFAULT false,
  cloturee_par  text,
  cloturee_le   timestamptz
);

CREATE TABLE IF NOT EXISTS public.yc_feuilles_presence (
  id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  periode    text NOT NULL CHECK (periode ~ '^[0-9]{4}-(0[1-9]|1[0-2])$'),   -- 'YYYY-MM'
  numero     text NOT NULL,
  edite_par  text,
  edite_le   timestamptz DEFAULT now()
);

-- ─── Colonnes d'identifiants, au type des tables existantes ────────────────
DO $$
DECLARE
  type_formation text;
  type_apprenant text;
BEGIN
  SELECT format_type(att.atttypid, att.atttypmod) INTO type_formation
  FROM pg_attribute att
  WHERE att.attrelid = 'public.yc_formations'::regclass AND att.attname = 'id' AND NOT att.attisdropped;
  SELECT format_type(att.atttypid, att.atttypmod) INTO type_apprenant
  FROM pg_attribute att
  WHERE att.attrelid = 'public.yc_apprenants'::regclass AND att.attname = 'id' AND NOT att.attisdropped;
  IF type_formation IS NULL OR type_apprenant IS NULL THEN
    RAISE EXCEPTION 'yc_formations.id ou yc_apprenants.id introuvable.';
  END IF;

  EXECUTE format('ALTER TABLE public.yc_presences ADD COLUMN IF NOT EXISTS apprenant_id %s NOT NULL', type_apprenant);
  EXECUTE format('ALTER TABLE public.yc_presences ADD COLUMN IF NOT EXISTS formation_id %s NOT NULL', type_formation);
  EXECUTE format('ALTER TABLE public.yc_seances ADD COLUMN IF NOT EXISTS formation_id %s NOT NULL', type_formation);
  EXECUTE format('ALTER TABLE public.yc_feuilles_presence ADD COLUMN IF NOT EXISTS formation_id %s NOT NULL', type_formation);

  -- Fonction de référence de feuille : paramètre au type de yc_formations.id.
  EXECUTE format($f$
    CREATE OR REPLACE FUNCTION public.yc_obtenir_feuille_presence(p_formation_id %s, p_periode text, p_edite_par text)
    RETURNS text
    LANGUAGE plpgsql
    AS $body$
    DECLARE
      v_numero text;
    BEGIN
      SELECT numero INTO v_numero FROM public.yc_feuilles_presence
       WHERE formation_id = p_formation_id AND periode = p_periode;
      IF FOUND THEN
        RETURN v_numero;                       -- réimpression : même référence
      END IF;
      -- Une seule attribution à la fois pour cette formation et ce mois.
      PERFORM pg_advisory_xact_lock(hashtext('yc_feuille_presence:' || p_formation_id::text || ':' || p_periode));
      SELECT numero INTO v_numero FROM public.yc_feuilles_presence
       WHERE formation_id = p_formation_id AND periode = p_periode;
      IF FOUND THEN
        RETURN v_numero;
      END IF;
      v_numero := public.yc_prochain_numero_presence(p_periode);
      INSERT INTO public.yc_feuilles_presence (formation_id, periode, numero, edite_par)
      VALUES (p_formation_id, p_periode, v_numero, p_edite_par);
      RETURN v_numero;
    END
    $body$;
  $f$, type_formation);
END $$;

-- ─── Unicités et index ─────────────────────────────────────────────────────
CREATE UNIQUE INDEX IF NOT EXISTS yc_presences_apprenant_date_uniq
  ON public.yc_presences (apprenant_id, date_seance);
CREATE INDEX IF NOT EXISTS yc_presences_formation_date_idx
  ON public.yc_presences (formation_id, date_seance);

CREATE UNIQUE INDEX IF NOT EXISTS yc_seances_formation_date_uniq
  ON public.yc_seances (formation_id, date_seance);

CREATE UNIQUE INDEX IF NOT EXISTS yc_feuilles_presence_formation_periode_uniq
  ON public.yc_feuilles_presence (formation_id, periode);
CREATE UNIQUE INDEX IF NOT EXISTS yc_feuilles_presence_numero_uniq
  ON public.yc_feuilles_presence (numero);

-- ─── Compteur atomique des références PRES-ANNÉE-MM-NNN ────────────────────
-- Défini avant son premier appel réel (les fonctions plpgsql ne résolvent les
-- noms qu'à l'exécution).
CREATE OR REPLACE FUNCTION public.yc_prochain_numero_presence(p_periode text)
RETURNS text
LANGUAGE plpgsql
AS $$
DECLARE
  v_cle text;
  v_n   integer;
BEGIN
  IF p_periode IS NULL OR p_periode !~ '^[0-9]{4}-(0[1-9]|1[0-2])$' THEN
    RAISE EXCEPTION 'Période invalide : % (attendu YYYY-MM)', p_periode;
  END IF;
  v_cle := 'dernier_pres_numero_' || replace(p_periode, '-', '');
  INSERT INTO public.yc_parametres (cle, valeur) VALUES (v_cle, '0')
  ON CONFLICT (cle) DO NOTHING;
  -- L'UPDATE verrouille la ligne du compteur : jamais deux fois le même numéro.
  UPDATE public.yc_parametres
     SET valeur = (COALESCE(NULLIF(valeur, ''), '0')::integer + 1)::text
   WHERE cle = v_cle
  RETURNING valeur::integer INTO v_n;
  RETURN 'PRES-' || p_periode || '-' || lpad(v_n::text, GREATEST(3, length(v_n::text)), '0');
END $$;

-- ─── Droits d'accès par l'API (clé anon), comme les autres tables yc_ ──────
-- DELETE sur yc_presences : retour d'une case à « non saisi ».
GRANT SELECT, INSERT, UPDATE, DELETE ON public.yc_presences, public.yc_seances TO anon, authenticated;
GRANT SELECT, INSERT, UPDATE ON public.yc_feuilles_presence TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.yc_prochain_numero_presence(text) TO anon, authenticated;
DO $$
BEGIN
  EXECUTE (
    SELECT format('GRANT EXECUTE ON FUNCTION %s TO anon, authenticated', p.oid::regprocedure)
    FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND p.proname = 'yc_obtenir_feuille_presence'
    LIMIT 1
  );
END $$;

COMMIT;

-- ─── RLS désactivée (Supabase la réactive sur les nouvelles tables) ────────
ALTER TABLE public.yc_presences          DISABLE ROW LEVEL SECURITY;
ALTER TABLE public.yc_seances            DISABLE ROW LEVEL SECURITY;
ALTER TABLE public.yc_feuilles_presence  DISABLE ROW LEVEL SECURITY;

NOTIFY pgrst, 'reload schema';

-- ═══════════════════════════════════════════════════════════════════════════
-- VÉRIFICATION (une seule requête, à lancer après l'exécution).
-- Attendu : tables = 3 | rls = « yc_feuilles_presence=false, yc_presences=false,
-- yc_seances=false » | fonctions = 2 | index_uniques = 4 | types_ok = true |
-- lignes = 0 | prochaine_reference = PRES-<mois en cours>-001 (simple lecture,
-- rien n'est attribué).
--
-- SELECT
--   (SELECT count(*) FROM information_schema.tables
--     WHERE table_schema = 'public'
--       AND table_name IN ('yc_presences', 'yc_seances', 'yc_feuilles_presence')) AS tables,
--   (SELECT string_agg(relname || '=' || relrowsecurity, ', ' ORDER BY relname) FROM pg_class
--     WHERE oid IN (to_regclass('public.yc_presences'), to_regclass('public.yc_seances'),
--                   to_regclass('public.yc_feuilles_presence'))) AS rls,
--   (SELECT count(*) FROM pg_proc
--     WHERE proname IN ('yc_prochain_numero_presence', 'yc_obtenir_feuille_presence')) AS fonctions,
--   (SELECT count(*) FROM pg_indexes WHERE schemaname = 'public'
--     AND indexname IN ('yc_presences_apprenant_date_uniq', 'yc_seances_formation_date_uniq',
--                       'yc_feuilles_presence_formation_periode_uniq', 'yc_feuilles_presence_numero_uniq')) AS index_uniques,
--   (SELECT bool_and(t.typ = ref.typ) FROM (
--       SELECT format_type(atttypid, atttypmod) AS typ, attrelid::regclass::text AS tab, attname FROM pg_attribute
--        WHERE attrelid IN (to_regclass('public.yc_presences'), to_regclass('public.yc_seances'),
--                           to_regclass('public.yc_feuilles_presence'))
--          AND attname IN ('formation_id', 'apprenant_id') AND NOT attisdropped) t
--     JOIN LATERAL (
--       SELECT format_type(atttypid, atttypmod) AS typ FROM pg_attribute
--        WHERE attrelid = CASE t.attname WHEN 'formation_id' THEN 'public.yc_formations'::regclass
--                                        ELSE 'public.yc_apprenants'::regclass END
--          AND attname = 'id') ref ON true) AS types_ok,
--   (SELECT (SELECT count(*) FROM public.yc_presences) + (SELECT count(*) FROM public.yc_seances)
--         + (SELECT count(*) FROM public.yc_feuilles_presence)) AS lignes,
--   (SELECT 'PRES-' || to_char(now(), 'YYYY-MM') || '-'
--           || lpad((COALESCE(NULLIF(max(valeur), ''), '0')::integer + 1)::text, 3, '0')
--      FROM public.yc_parametres WHERE cle = 'dernier_pres_numero_' || to_char(now(), 'YYYYMM')) AS prochaine_reference;
-- ═══════════════════════════════════════════════════════════════════════════
