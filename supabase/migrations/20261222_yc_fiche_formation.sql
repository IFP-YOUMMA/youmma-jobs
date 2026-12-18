-- ═══════════════════════════════════════════════════════════════════════════
-- YOUMMA CENTER — Fiche de formation (apprenant)
-- ═══════════════════════════════════════════════════════════════════════════
-- ⚠️ À exécuter manuellement dans le SQL Editor de Supabase, après relecture.
-- yc_apprenants :
--   - numero_dossier : FOR-ANNÉE-NNN, unique, attribué à l'insertion par un
--     trigger (compteur dans yc_parametres, verrou de ligne = atomique), puis
--     rempli pour les apprenants existants (seule cette colonne est écrite,
--     dans l'ordre d'inscription) ;
--   - formule : 'groupe' (défaut) ou 'individuel' ;
--   - inscrit_par : nom de l'agent qui inscrit (NULL pour les existants).
-- Aucune nouvelle table. (Option B retenue : pas de table des versements.)
-- Exécuté le 18/12/2026, vérifications OK.
--
-- Idempotent, aucune suppression de données.
-- ═══════════════════════════════════════════════════════════════════════════


BEGIN;

ALTER TABLE public.yc_apprenants
  ADD COLUMN IF NOT EXISTS numero_dossier text,
  ADD COLUMN IF NOT EXISTS formule        text NOT NULL DEFAULT 'groupe',
  ADD COLUMN IF NOT EXISTS inscrit_par    text;

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint
                 WHERE conrelid = 'public.yc_apprenants'::regclass
                   AND conname = 'yc_apprenants_formule_check') THEN
    ALTER TABLE public.yc_apprenants
      ADD CONSTRAINT yc_apprenants_formule_check CHECK (formule IN ('groupe', 'individuel'));
  END IF;
END $$;

CREATE UNIQUE INDEX IF NOT EXISTS yc_apprenants_numero_dossier_uniq
  ON public.yc_apprenants (numero_dossier)
  WHERE numero_dossier IS NOT NULL;

-- Prochain numéro de dossier d'une année. L'UPDATE verrouille la ligne du
-- compteur : deux inscriptions simultanées ne peuvent pas obtenir le même.
CREATE OR REPLACE FUNCTION public.yc_prochain_numero_dossier(p_annee text)
RETURNS text
LANGUAGE plpgsql
AS $$
DECLARE
  v_cle text := 'dernier_dossier_numero_' || p_annee;
  v_n   integer;
BEGIN
  INSERT INTO public.yc_parametres (cle, valeur) VALUES (v_cle, '0')
  ON CONFLICT (cle) DO NOTHING;
  UPDATE public.yc_parametres
     SET valeur = (COALESCE(NULLIF(valeur, ''), '0')::integer + 1)::text
   WHERE cle = v_cle
  RETURNING valeur::integer INTO v_n;
  -- Au moins 3 chiffres, sans jamais tronquer au-delà de 999.
  RETURN 'FOR-' || p_annee || '-' || lpad(v_n::text, GREATEST(3, length(v_n::text)), '0');
END $$;

CREATE OR REPLACE FUNCTION public.yc_attribuer_numero_dossier()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
  IF NEW.numero_dossier IS NULL THEN
    NEW.numero_dossier := public.yc_prochain_numero_dossier(
      to_char(COALESCE(NEW.created_at, now()), 'YYYY'));
  END IF;
  RETURN NEW;
END $$;

DROP TRIGGER IF EXISTS yc_apprenants_numero_dossier ON public.yc_apprenants;
CREATE TRIGGER yc_apprenants_numero_dossier
  BEFORE INSERT ON public.yc_apprenants
  FOR EACH ROW EXECUTE FUNCTION public.yc_attribuer_numero_dossier();

-- Apprenants existants : numéro attribué dans l'ordre d'inscription, par
-- année d'inscription. Seule la colonne numero_dossier est écrite.
DO $$
DECLARE
  r record;
BEGIN
  FOR r IN
    SELECT id, created_at FROM public.yc_apprenants
    WHERE numero_dossier IS NULL
    ORDER BY created_at NULLS LAST, id
  LOOP
    UPDATE public.yc_apprenants
       SET numero_dossier = public.yc_prochain_numero_dossier(to_char(COALESCE(r.created_at, now()), 'YYYY'))
     WHERE id = r.id;
  END LOOP;
END $$;

COMMIT;

-- RLS inchangée (désactivée, comme les autres yc_) : aucune nouvelle table ici.
NOTIFY pgrst, 'reload schema';

-- VÉRIFICATIONS
-- a) 3 colonnes :
--   SELECT column_name, data_type, column_default, is_nullable FROM information_schema.columns
--   WHERE table_schema = 'public' AND table_name = 'yc_apprenants'
--     AND column_name IN ('numero_dossier', 'formule', 'inscrit_par') ORDER BY column_name;
-- b) Aucun apprenant sans numéro, aucun doublon (doit renvoyer 0 | total | total) :
--   SELECT count(*) FILTER (WHERE numero_dossier IS NULL) AS sans_numero,
--          count(*) AS total, count(DISTINCT numero_dossier) AS numeros_distincts
--   FROM public.yc_apprenants;
-- c) Aperçu :
--   SELECT numero_dossier, nom, formule, created_at FROM public.yc_apprenants ORDER BY created_at LIMIT 10;
-- ═══════════════════════════════════════════════════════════════════════════
