-- ═══════════════════════════════════════════════════════════════════════════
-- YC_TACHES ↔ YC_CAISSE — acompte, ajustement, validation, suppression
-- (fonctions RPC appelées par youmma-center.html)
-- ═══════════════════════════════════════════════════════════════════════════
-- ⚠️ À exécuter manuellement dans l'éditeur SQL Supabase, après relecture,
-- et APRÈS 20261002_yc_tarifs_delai_et_taches_lignes.sql (déjà exécutée).
--
-- Chaque fonction s'exécute dans une seule transaction : la tâche et son
-- écriture de caisse sont enregistrées ensemble, ou pas du tout.
--
--   1. yc_creer_tache_avec_acompte : crée la tâche + l'entrée "Acompte" en
--      caisse (si acompte > 0).
--   2. yc_ajuster_acompte_tache    : change l'acompte d'une tâche non validée
--      + écriture d'ajustement (entrée si hausse, sortie si baisse).
--   3. yc_valider_payer_tache      : valide la tâche et n'encaisse que
--      montant − (entrées − sorties déjà en caisse pour cette tâche).
--   4. yc_supprimer_tache          : supprime la tâche ; si de l'argent net a
--      été encaissé, exige p_rembourser = true et enregistre une sortie
--      "Remboursement".
--
-- Mode de paiement (p_mode_paiement) : 'cash' (Espèces, par défaut) ou
-- 'orange_money' — mêmes valeurs que le reste de youmma-center.html
-- (Encaisser, inscriptions et versements de formation). Toute autre valeur
-- est refusée. Il est toujours écrit explicitement : le défaut 'especes' de
-- la colonne yc_caisse.mode_paiement n'est donc jamais utilisé ici.
--
-- Schéma vérifié (12/2026) :
--   - yc_caisse.tache_id → FOREIGN KEY vers yc_taches(id) sans ON DELETE
--     (NO ACTION) : la suppression d'une tâche serait refusée tant qu'une
--     écriture de caisse la référence. yc_supprimer_tache CONSERVE donc ces
--     écritures (montants, libellés, modes intacts) et remet seulement leur
--     tache_id à NULL avant de supprimer la tâche.
--   - yc_caisse.montant est un BIGINT : les montants sont convertis en
--     entier à l'insertion (les GNF sont entiers).
--   - yc_documents.tache_id n'a pas de clé étrangère : une facture liée ne
--     bloque pas la suppression (elle garde un tache_id orphelin).
--
-- SECURITY INVOKER (défaut) : les fonctions s'exécutent avec les droits de
-- l'appelant, donc avec exactement les mêmes policies RLS que les
-- insert/update/delete que le front faisait déjà directement.
-- Limite connue : l'authentification YOUMMA CENTER se fait par PIN côté
-- navigateur (clé anon) ; la base ne connaît pas le rôle gérant/agent. Le
-- blocage "agents" de la suppression est donc appliqué dans le front.
--
-- Aucune table modifiée, aucune donnée existante corrigée.
-- ═══════════════════════════════════════════════════════════════════════════

BEGIN;

-- Anciennes signatures (version sans mode de paiement), au cas où une
-- version précédente de ce fichier aurait été exécutée : évite les doublons
-- de fonctions de même nom.
DROP FUNCTION IF EXISTS yc_creer_tache_avec_acompte(jsonb, date, text);
DROP FUNCTION IF EXISTS yc_ajuster_acompte_tache(uuid, numeric, text, date);
DROP FUNCTION IF EXISTS yc_valider_payer_tache(uuid, text, date);
DROP FUNCTION IF EXISTS yc_supprimer_tache(uuid, text, date, boolean);

-- ─── 1. Création de tâche + acompte en caisse ──────────────────────────────
CREATE OR REPLACE FUNCTION yc_creer_tache_avec_acompte(
  p_tache          jsonb,
  p_date_caisse    date,
  p_libelle_caisse text DEFAULT NULL,
  p_mode_paiement  text DEFAULT 'cash'
)
RETURNS yc_taches
LANGUAGE plpgsql
SET search_path = public
AS $$
DECLARE
  v_tache   yc_taches;
  v_montant numeric := COALESCE((p_tache->>'montant')::numeric, 0);
  v_acompte numeric := COALESCE((p_tache->>'acompte')::numeric, 0);
BEGIN
  IF p_mode_paiement IS NULL OR p_mode_paiement NOT IN ('cash', 'orange_money') THEN
    RAISE EXCEPTION 'Mode de paiement invalide : %.', p_mode_paiement;
  END IF;
  IF v_acompte < 0 THEN
    RAISE EXCEPTION 'L''acompte ne peut pas être négatif.';
  END IF;
  IF v_acompte > v_montant THEN
    RAISE EXCEPTION 'L''acompte (%) dépasse le montant de la tâche (%).', v_acompte, v_montant;
  END IF;

  INSERT INTO yc_taches (
    client_nom, client_telephone, client_adresse, type_service, description,
    montant, acompte, lignes, date_livraison_prevue, priorite, date_livraison,
    notes, statut, agent_nom, date_creation
  ) VALUES (
    p_tache->>'client_nom',
    p_tache->>'client_telephone',
    p_tache->>'client_adresse',
    p_tache->>'type_service',
    p_tache->>'description',
    v_montant,
    v_acompte,
    p_tache->'lignes',
    (p_tache->>'date_livraison_prevue')::date,
    COALESCE(p_tache->>'priorite', 'normale'),
    (p_tache->>'date_livraison')::timestamptz,
    p_tache->>'notes',
    'attente',
    p_tache->>'agent_nom',
    COALESCE((p_tache->>'date_creation')::timestamptz, now())
  )
  RETURNING * INTO v_tache;

  IF v_acompte > 0 THEN
    INSERT INTO yc_caisse (date, libelle, type, montant, mode_paiement, categorie, agent_nom, tache_id)
    VALUES (
      p_date_caisse,
      COALESCE(p_libelle_caisse, 'Acompte tâche — ' || v_tache.client_nom),
      'entree', v_acompte, p_mode_paiement, 'prestation', v_tache.agent_nom, v_tache.id
    );
  END IF;

  RETURN v_tache;
END;
$$;

-- ─── 2. Modification de l'acompte + écriture d'ajustement ──────────────────
-- Hausse : entrée de l'écart. Baisse : sortie de l'écart, plafonnée à ce qui
-- est réellement en caisse pour la tâche (on ne rembourse jamais un argent
-- qui n'a pas été enregistré, cas des tâches créées avant cette migration).
CREATE OR REPLACE FUNCTION yc_ajuster_acompte_tache(
  p_tache_id       uuid,
  p_nouvel_acompte numeric,
  p_agent_nom      text,
  p_date_caisse    date,
  p_mode_paiement  text DEFAULT 'cash'
)
RETURNS jsonb
LANGUAGE plpgsql
SET search_path = public
AS $$
DECLARE
  v_tache yc_taches;
  v_ecart numeric;
  v_net   numeric;
  v_type  text := NULL;
  v_mvt   numeric := 0;
BEGIN
  IF p_mode_paiement IS NULL OR p_mode_paiement NOT IN ('cash', 'orange_money') THEN
    RAISE EXCEPTION 'Mode de paiement invalide : %.', p_mode_paiement;
  END IF;

  SELECT * INTO v_tache FROM yc_taches WHERE id = p_tache_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Tâche introuvable.';
  END IF;
  IF v_tache.statut = 'valide' THEN
    RAISE EXCEPTION 'Tâche déjà validée : l''acompte ne peut plus être modifié.';
  END IF;
  IF p_nouvel_acompte < 0 THEN
    RAISE EXCEPTION 'L''acompte ne peut pas être négatif.';
  END IF;

  v_ecart := p_nouvel_acompte - COALESCE(v_tache.acompte, 0);
  IF v_ecart = 0 THEN
    RETURN jsonb_build_object('ecart', 0, 'type', NULL, 'montant', 0);
  END IF;

  UPDATE yc_taches SET acompte = p_nouvel_acompte WHERE id = p_tache_id;

  IF v_ecart > 0 THEN
    v_type := 'entree';
    v_mvt  := v_ecart;
  ELSE
    SELECT COALESCE(SUM(CASE WHEN type = 'entree' THEN montant ELSE -montant END), 0)
      INTO v_net FROM yc_caisse WHERE tache_id = p_tache_id;
    v_mvt := LEAST(-v_ecart, GREATEST(v_net, 0));
    IF v_mvt > 0 THEN v_type := 'sortie'; END IF;
  END IF;

  IF v_mvt > 0 THEN
    INSERT INTO yc_caisse (date, libelle, type, montant, mode_paiement, categorie, agent_nom, tache_id)
    VALUES (p_date_caisse, 'Ajustement acompte — ' || v_tache.client_nom,
            v_type, v_mvt, p_mode_paiement, 'prestation', p_agent_nom, p_tache_id);
  END IF;

  RETURN jsonb_build_object('ecart', v_ecart, 'type', v_type, 'montant', v_mvt);
END;
$$;

-- ─── 3. Validation : n'encaisser que le reste dû ───────────────────────────
CREATE OR REPLACE FUNCTION yc_valider_payer_tache(
  p_tache_id      uuid,
  p_comptable_nom text,
  p_date_caisse   date,
  p_mode_paiement text DEFAULT 'cash'
)
RETURNS jsonb
LANGUAGE plpgsql
SET search_path = public
AS $$
DECLARE
  v_tache yc_taches;
  v_net   numeric;
  v_solde numeric;
BEGIN
  IF p_mode_paiement IS NULL OR p_mode_paiement NOT IN ('cash', 'orange_money') THEN
    RAISE EXCEPTION 'Mode de paiement invalide : %.', p_mode_paiement;
  END IF;

  SELECT * INTO v_tache FROM yc_taches WHERE id = p_tache_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Tâche introuvable.';
  END IF;
  IF v_tache.statut = 'valide' THEN
    RAISE EXCEPTION 'Cette tâche est déjà validée.';
  END IF;

  SELECT COALESCE(SUM(CASE WHEN type = 'entree' THEN montant ELSE -montant END), 0)
    INTO v_net FROM yc_caisse WHERE tache_id = p_tache_id;
  v_solde := COALESCE(v_tache.montant, 0) - v_net;

  UPDATE yc_taches
     SET statut = 'valide', date_validation = now(), comptable_nom = p_comptable_nom
   WHERE id = p_tache_id;

  IF v_solde > 0 THEN
    INSERT INTO yc_caisse (date, libelle, type, montant, mode_paiement, categorie, agent_nom, tache_id)
    VALUES (p_date_caisse, 'Tâche: ' || v_tache.client_nom, 'entree', v_solde,
            p_mode_paiement, 'prestation', p_comptable_nom, p_tache_id);
  END IF;

  RETURN jsonb_build_object(
    'deja_encaisse',  v_net,
    'solde_encaisse', GREATEST(v_solde, 0),
    'trop_percu',     GREATEST(-v_solde, 0)
  );
END;
$$;

-- ─── 4. Suppression avec remboursement, historique conservé ────────────────
CREATE OR REPLACE FUNCTION yc_supprimer_tache(
  p_tache_id      uuid,
  p_auteur_nom    text,
  p_date_caisse   date,
  p_rembourser    boolean DEFAULT false,
  p_mode_paiement text DEFAULT 'cash'
)
RETURNS jsonb
LANGUAGE plpgsql
SET search_path = public
AS $$
DECLARE
  v_tache yc_taches;
  v_net   numeric;
BEGIN
  IF p_mode_paiement IS NULL OR p_mode_paiement NOT IN ('cash', 'orange_money') THEN
    RAISE EXCEPTION 'Mode de paiement invalide : %.', p_mode_paiement;
  END IF;

  SELECT * INTO v_tache FROM yc_taches WHERE id = p_tache_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Tâche introuvable.';
  END IF;

  SELECT COALESCE(SUM(CASE WHEN type = 'entree' THEN montant ELSE -montant END), 0)
    INTO v_net FROM yc_caisse WHERE tache_id = p_tache_id;

  IF v_net > 0 AND NOT p_rembourser THEN
    RAISE EXCEPTION 'Cette tâche a % GNF encaissés : remboursement à confirmer.', v_net;
  END IF;

  IF v_net > 0 THEN
    INSERT INTO yc_caisse (date, libelle, type, montant, mode_paiement, categorie, agent_nom, tache_id)
    VALUES (p_date_caisse, 'Remboursement — ' || v_tache.client_nom || ' (tâche supprimée)',
            'sortie', v_net, p_mode_paiement, 'prestation', p_auteur_nom, NULL);
  END IF;

  -- Historique conservé : on détache seulement le lien vers la tâche
  -- (obligatoire : la clé étrangère yc_caisse_tache_id_fkey bloquerait
  -- sinon la suppression).
  UPDATE yc_caisse SET tache_id = NULL WHERE tache_id = p_tache_id;

  DELETE FROM yc_taches WHERE id = p_tache_id;

  RETURN jsonb_build_object('rembourse', GREATEST(v_net, 0));
END;
$$;

GRANT EXECUTE ON FUNCTION yc_creer_tache_avec_acompte(jsonb, date, text, text)        TO anon, authenticated;
GRANT EXECUTE ON FUNCTION yc_ajuster_acompte_tache(uuid, numeric, text, date, text)   TO anon, authenticated;
GRANT EXECUTE ON FUNCTION yc_valider_payer_tache(uuid, text, date, text)              TO anon, authenticated;
GRANT EXECUTE ON FUNCTION yc_supprimer_tache(uuid, text, date, boolean, text)         TO anon, authenticated;

COMMIT;

-- Recharger le cache de schéma de l'API (sinon les RPC peuvent répondre
-- "Could not find the function" pendant quelques minutes).
NOTIFY pgrst, 'reload schema';

-- ═══════════════════════════════════════════════════════════════════════════
-- VÉRIFICATION (doit renvoyer exactement 4 lignes, une par fonction)
--   SELECT proname, pg_get_function_identity_arguments(oid) AS arguments
--   FROM pg_proc
--   WHERE proname IN ('yc_creer_tache_avec_acompte', 'yc_ajuster_acompte_tache',
--                     'yc_valider_payer_tache', 'yc_supprimer_tache');
-- ═══════════════════════════════════════════════════════════════════════════
