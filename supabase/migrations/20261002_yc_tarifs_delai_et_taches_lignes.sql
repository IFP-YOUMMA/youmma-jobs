-- ═══════════════════════════════════════════════════════════════════════════
-- YC_TARIFS.delai_jours + YC_TACHES.lignes / date_livraison_prevue
-- (migration manquante du commit 53e24a4 — recherche de services dans la
-- grille tarifaire pour la modale "Nouvelle tâche" de YOUMMA CENTER)
-- ═══════════════════════════════════════════════════════════════════════════
-- ⚠️ À exécuter manuellement dans l'éditeur SQL Supabase, après relecture.
--
-- Types déduits de youmma-center.html :
--   - yc_tarifs.delai_jours : entier ≥ 0 (saveArticle() et l'import CSV
--     envoient toujours Math.max(0, Math.round(...)) ; 0 s'affiche
--     "Immédiat").
--   - yc_taches.lignes : tableau JSON d'objets { tarif_id, designation,
--     categorie, unite, quantite, prix_grille, prix_unitaire, delai_jours,
--     total }. Le front teste "t.lignes && t.lignes.length" : NULL = ancienne
--     tâche sans lignes (comportement de repli conservé).
--   - yc_taches.date_livraison_prevue : valeur d'un <input type="date">
--     ("AAAA-MM-JJ"), relue telle quelle dans ce même champ → type DATE.
--
-- Tant que cette migration n'est pas appliquée, creerTache() et saveArticle()
-- échouent (colonnes inconnues) : création/modification de tâches et
-- d'articles impossibles.
--
-- Aucune donnée existante supprimée ni modifiée : ajout de colonnes
-- uniquement, idempotent (IF NOT EXISTS).
-- ═══════════════════════════════════════════════════════════════════════════

BEGIN;

ALTER TABLE yc_tarifs
  ADD COLUMN IF NOT EXISTS delai_jours INTEGER NOT NULL DEFAULT 0;

ALTER TABLE yc_taches
  ADD COLUMN IF NOT EXISTS lignes JSONB,
  ADD COLUMN IF NOT EXISTS date_livraison_prevue DATE;

COMMIT;

-- ═══════════════════════════════════════════════════════════════════════════
-- RÉSUMÉ POUR RELECTURE
-- ═══════════════════════════════════════════════════════════════════════════
-- A. yc_tarifs.delai_jours INTEGER NOT NULL DEFAULT 0 : les articles
--    existants reçoivent 0 ("Immédiat") — même lecture que le front, qui
--    traite déjà une valeur absente comme 0.
-- B. yc_taches.lignes JSONB et yc_taches.date_livraison_prevue DATE :
--    nullable, sans défaut ; les tâches existantes restent à NULL et
--    gardent l'affichage / la facturation d'avant.
-- C. Aucune colonne, contrainte, policy RLS ou trigger existant modifié.
--
-- Vérification après exécution (doit renvoyer 3 lignes) :
--   SELECT table_name, column_name, data_type
--   FROM information_schema.columns
--   WHERE (table_name = 'yc_tarifs' AND column_name = 'delai_jours')
--      OR (table_name = 'yc_taches' AND column_name IN ('lignes', 'date_livraison_prevue'));
-- ═══════════════════════════════════════════════════════════════════════════
