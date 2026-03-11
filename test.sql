CREATE
OR REPLACE FUNCTION get_combined_evaluation_score(p_evaluation_ids INTEGER []) RETURNS TABLE (
    "evaluationId" INTEGER,
    final_score NUMERIC,
    final_score_tester TEXT,
    segments JSONB,
    questions JSONB
) LANGUAGE sql AS $$
/* =========================================================
 STEP 1 — CANONICAL RESPONSES
 One row per (formId, questionId)
 Prefer answered rows over NA
 Scoped to given evaluation IDs
 ========================================================= */
WITH canonical_responses AS (
    SELECT
        DISTINCT ON (er."formId", er."questionId") ef."evaluationId",
        er."formId",
        er."questionId",
        er.rating,
        er."isNA"
    FROM
        evaluation_responses er
        JOIN evaluation_forms ef ON ef."formId" = er."formId"
        AND ef.status = 'approved'
        AND ef."deletedAt" is NULL
    WHERE
        ef."evaluationId" = ANY (p_evaluation_ids)
    ORDER BY
        er."formId",
        er."questionId",
        (er."isNA" IS TRUE),
        -- answered first
        er."updatedAt" DESC
),
/* ---------- TOP 20% QUESTION AVG ---------- */
question_top20 AS (
    SELECT
        t."evaluationId",
        t."questionId",
        AVG(t.rating) AS question_avg_top20
    FROM (
        SELECT
            cr."evaluationId",
            cr."questionId",
            cr.rating,
            NTILE(5) OVER (
                PARTITION BY cr."evaluationId", cr."questionId"
                ORDER BY cr.rating DESC
            ) AS bucket
        FROM canonical_responses cr
        WHERE cr.rating IS NOT NULL
    ) t
    WHERE t.bucket = 1
    GROUP BY t."evaluationId", t."questionId"
),
/* =========================================================
 STEP 2 — SEGMENT STATUS
 Count answered vs total questions per form + segment
 ========================================================= */
segment_status AS (
    SELECT
        cr."evaluationId",
        cr."formId",
        eq."segmentId",
        (eq.segment ->> 'segmentName') AS "segmentName",
        (eq.segment ->> 'orderIndex') AS "orderIndex",
        (eq.segment ->> 'ratio') :: NUMERIC AS original_ratio,
        COUNT(cr."questionId") AS total_questions,
        COUNT(cr."questionId") FILTER (
            WHERE
                cr."isNA" IS NOT TRUE
        ) AS answered_questions
    FROM
        canonical_responses cr
        JOIN evaluation_questions eq ON eq."questionId" = cr."questionId"
    GROUP BY
        cr."evaluationId",
        cr."formId",
        eq."segmentId",
        eq.segment
),
/* =========================================================
 STEP 3 — SEGMENT POOL
 Split ratios into valid vs invalid pools (per form)
 ========================================================= */
segment_pool AS (
    SELECT
        "evaluationId",
        "formId",
        SUM(original_ratio) FILTER (
            WHERE
                answered_questions > 0
        ) AS valid_sum,
        SUM(original_ratio) FILTER (
            WHERE
                answered_questions = 0
        ) AS pool_sum
    FROM
        segment_status
    GROUP BY
        "evaluationId",
        "formId"
),
/* =========================================================
 STEP 4 — UPDATED SEGMENT RATIO (REDISTRIBUTION)
 ========================================================= */
updated_segment_ratio AS (
    SELECT
        ss."evaluationId",
        ss."formId",
        ss."segmentId",
        ss."segmentName",
        ss."orderIndex",
        ss.original_ratio,
        CASE
            WHEN ss.answered_questions > 0 THEN ROUND(
                ss.original_ratio
                + (ss.original_ratio /
                    (CASE WHEN sp.valid_sum > 0 THEN sp.valid_sum ELSE 1 END)
                )
                * (CASE WHEN sp.pool_sum > 0 THEN sp.pool_sum ELSE 0 END),
                2
            )
            ELSE 0
        END AS new_segment_ratio
    FROM
        segment_status ss
        JOIN segment_pool sp ON sp."evaluationId" = ss."evaluationId"
        AND sp."formId" = ss."formId"
),
/* =========================================================
 STEP 5 — QUESTION COUNTS PER FORM + SEGMENT
 ========================================================= */
question_counts AS (
    SELECT
        cr."evaluationId",
        cr."formId",
        eq."segmentId",
        COUNT(*) AS total_questions,
        COUNT(*) FILTER (
            WHERE
                cr."isNA" IS NOT TRUE
        ) AS valid_questions,
        COUNT(*) FILTER (
            WHERE
                cr."isNA" IS TRUE
        ) AS invalid_questions
    FROM
        canonical_responses cr
        JOIN evaluation_questions eq ON eq."questionId" = cr."questionId"
    GROUP BY
        cr."evaluationId",
        cr."formId",
        eq."segmentId"
),
/* =========================================================
 STEP 6 — QUESTION SCORE
 Implements:
 Avg Question = only valid rating score / valid question count
 ========================================================= */
question_rating AS (
    SELECT
        cr."evaluationId",
        cr."formId",
        eq."segmentId",
        cr."questionId",
        cr.rating,
        usr."new_segment_ratio",
        qc.valid_questions,
        usr."original_ratio" as ratio,
        eq."questionTitle",
        eq."questionDescription",
        usr."segmentName",
        usr."orderIndex"
    FROM
        canonical_responses cr
        JOIN evaluation_questions eq ON eq."questionId" = cr."questionId"
        JOIN updated_segment_ratio usr ON usr."evaluationId" = cr."evaluationId"
        AND usr."formId" = cr."formId"
        AND usr."segmentId" = eq."segmentId"
        JOIN question_counts qc ON qc."evaluationId" = cr."evaluationId"
        AND qc."formId" = cr."formId"
        AND qc."segmentId" = eq."segmentId"
    ORDER BY
        cr."questionId"
),
/* =========================================================
 STEP 7 — QUESTION AVERAGE (PER EVALUATION)
 ========================================================= */
question_final AS (
    SELECT
        qr."evaluationId",
        qr."segmentId",
        qr."segmentName",
        qr."questionId",
        MAX(qr."new_segment_ratio") as "new_segment_ratio",
        MAX(qr."ratio") as "ratio",
        AVG(qr.rating) AS question_avg,
        MAX(qt.question_avg_top20) AS question_avg_top20,
        'AVG(' || STRING_AGG(ROUND(qr.rating, 2) :: text, ',') || ')' AS question_avg_tester,
        MAX(qr."questionTitle") as "questionTitle",
        MAX(qr."questionDescription") as "questionDescription",
        MAX(qr."orderIndex") as "orderIndex"
    FROM
        question_rating qr
        LEFT JOIN question_top20 qt ON qt."evaluationId" = qr."evaluationId" AND qt."questionId" = qr."questionId"
    GROUP BY
        qr."evaluationId",
        qr."segmentId",
        qr."segmentName",
        qr."questionId"
),
/* =========================================================
 STEP 8 — SEGMENT SCORE
 ========================================================= */
segment_score AS (
    SELECT
        "evaluationId",
        "segmentId",
        "segmentName",
        MAX("orderIndex") as "orderIndex",
        MAX("new_segment_ratio") as "new_segment_ratio",
        MAX("ratio") as "ratio",
        AVG(question_avg) AS segment_score,
        AVG(question_avg_top20) AS segment_avg_top20,
        'AVG(' || STRING_AGG(ROUND(question_avg, 2) :: text, ',') || ')' AS segment_score_tester
    FROM
        question_final
    GROUP BY
        "evaluationId",
        "segmentId",
        "segmentName"
),
/* =========================================================
 STEP 9 — Capture invalid segments per form
 ========================================================= */
form_segment_signature AS (
    SELECT
        "evaluationId",
        "formId",
        ARRAY_AGG("segmentId" ORDER BY "segmentId") AS filled_segments
    FROM segment_status
    WHERE answered_questions > 0
    GROUP BY "evaluationId", "formId"
),
/* =========================================================
 STEP 10 — Capture invalid segments per form
 ========================================================= */
segment_mismatch AS (
    SELECT
        "evaluationId",
        COUNT(DISTINCT filled_segments) > 1 AS mismatch
    FROM form_segment_signature
    GROUP BY "evaluationId"
),
/* =========================================================
 STEP 11 — Capture invalid segments per form
 ========================================================= */
segment_score_with_ratio_choice AS (
    SELECT
        ss."evaluationId",
        ss."segmentId",
        ss."segmentName",
        ss."orderIndex",
        ss."segment_score",
        ss.segment_avg_top20,
        ss."new_segment_ratio",
        ss.segment_score_tester,
        ss."ratio" as "original_ratio",
        CASE
            WHEN isc.mismatch = FALSE THEN ss.new_segment_ratio
            ELSE ss.ratio
        END AS effective_ratio
    FROM
        segment_score ss
        JOIN segment_mismatch isc ON isc."evaluationId" = ss."evaluationId"
)
/* =========================================================
 FINAL — COMBINED SCORE PER EVALUATION
 ========================================================= */
SELECT
    "evaluationId",
    ROUND(
        COALESCE(
            SUM(
                COALESCE(sc."segment_score", 0) * (sc.effective_ratio / 100)
            ),
            0
        ),
        2
    ) AS final_score,
    'SUM(' || STRING_AGG(
        '(' || ROUND(COALESCE(sc.segment_score, 0), 2) :: text || ' * ' || ROUND(sc.effective_ratio, 2) :: text || '%)',
        ', '
    ) || ')' AS final_score_tester,
    JSON_AGG(
        JSON_BUILD_OBJECT(
            'segmentId', sc."segmentId",
            'segmentName', sc."segmentName",
            'orderIndex', sc."orderIndex",
            'originalRatio', sc."original_ratio",
            'ratio', sc.effective_ratio,
            'ajustedRatio', sc.new_segment_ratio,
            'score', ROUND(COALESCE(sc."segment_score", 0),2),
            'avgRating', ROUND(COALESCE(sc."segment_score", 0),2),
            'avgTop20Rating', ROUND(COALESCE(sc.segment_avg_top20, 0),2),
            'avgRatingTester', sc.segment_score_tester
        )
    ) AS segments,
    /* QUESTIONS */
    (
        SELECT
            JSON_AGG(
                JSON_BUILD_OBJECT(
                    'questionId', qf."questionId",
                    'questionTitle', qf."questionTitle",
                    'questionDescription', qf."questionDescription",
                    'segmentId', qf."segmentId",
                    'segmentName', qf."segmentName",
                    'ratio', qf."ratio",
                    'score', ROUND(qf.question_avg,2):: numeric,
                    'avgRating', ROUND(qf.question_avg,2):: numeric,
                    'avgTop20Rating', ROUND(qf.question_avg_top20,2):: numeric,
                    'avgRatingTester', qf.question_avg_tester
                )
            )
        FROM
            question_final qf
        WHERE
            qf."evaluationId" = sc."evaluationId"
    ) AS questions
FROM
    segment_score_with_ratio_choice sc
GROUP BY
    "evaluationId"
ORDER BY
    "evaluationId";

$$;
