-- ============================================================================
-- 20261203000008_fix_strike_rotation_and_gully_bowler_overs.sql
-- 1. Fix strike rotation for odd runs (1, 3, 5, etc.) in both International
--    (rpc_score_delivery) and Gully Team (rpc_gully_score_delivery) matches:
--    do NOT overwrite v_running_runs with runsCompletedBeforeDismissal when
--    the delivery is NOT a wicket (previously a default 0 payload overwrote it).
--    Also include extra running runs on NO_BALL when computing v_running_runs.
-- 2. Fix Gully bowler over allocation defaults & change-bowler validation:
--    - Allow single-bowler teams/matches to bowl consecutive overs.
--    - Default fallback allocation uses CEIL(total_overs / available_bowlers)
--      instead of 1.
--    - Enforce allocated_overs cleanly with MAX_LIMIT safety fallback when total
--      team allocation is less than match total_overs.
-- ============================================================================

-- 1. Fix rpc_create_gully_team_match (enforce sensible fallback & >=1 for MAX_LIMIT)
CREATE OR REPLACE FUNCTION public.rpc_create_gully_team_match(
    p_match_date TIMESTAMPTZ,
    p_venue TEXT,
    p_total_overs INT,
    p_bowling_allocation_rule public.bowling_allocation_rule,
    p_team_a_name TEXT,
    p_team_a_player_ids UUID[],
    p_team_a_captain_id UUID,
    p_team_a_allocations JSONB,
    p_team_b_name TEXT,
    p_team_b_player_ids UUID[],
    p_team_b_captain_id UUID,
    p_team_b_allocations JSONB,
    p_toss_winner_team TEXT DEFAULT NULL,
    p_toss_decision public.toss_decision DEFAULT NULL,
    p_striker_id UUID DEFAULT NULL,
    p_non_striker_id UUID DEFAULT NULL,
    p_bowler_id UUID DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_team_id UUID;
    v_match_id UUID;
    v_temp_team_a_id UUID;
    v_temp_team_b_id UUID;
    v_toss_winner_id UUID;
    v_innings_id UUID;
    v_batting_temp_team_id UUID;
    v_bowling_temp_team_id UUID;
    v_batting_team_name TEXT;
    v_bowling_team_name TEXT;
    v_status public.match_status;
    v_pid UUID;
    v_alloc INT;
    v_default_alloc_a INT;
    v_default_alloc_b INT;
    v_is_live BOOLEAN;
    v_open_bowler_default INT;
BEGIN
    v_team_id := public.current_team_id();
    IF v_team_id IS NULL THEN
        RAISE EXCEPTION 'Not authenticated or team not found';
    END IF;

    IF array_length(p_team_a_player_ids, 1) IS NULL OR array_length(p_team_b_player_ids, 1) IS NULL THEN
        RAISE EXCEPTION 'Both Team A and Team B must have players selected';
    END IF;

    IF p_striker_id IS NOT NULL AND p_non_striker_id IS NOT NULL AND p_striker_id = p_non_striker_id THEN
        RAISE EXCEPTION 'Striker and non-striker must be different players';
    END IF;

    v_default_alloc_a := GREATEST(1, CEIL(p_total_overs::FLOAT / array_length(p_team_a_player_ids, 1))::INT);
    v_default_alloc_b := GREATEST(1, CEIL(p_total_overs::FLOAT / array_length(p_team_b_player_ids, 1))::INT);

    v_is_live := (p_toss_winner_team IS NOT NULL AND p_toss_decision IS NOT NULL AND p_striker_id IS NOT NULL AND p_bowler_id IS NOT NULL);
    IF v_is_live THEN
        v_status := 'LIVE'::public.match_status;
    ELSE
        v_status := 'UPCOMING'::public.match_status;
    END IF;

    INSERT INTO public.gully_matches (
        registered_team_id,
        match_type,
        match_date,
        venue,
        status,
        total_overs,
        players_per_team,
        bowling_allocation_rule,
        toss_decision
    ) VALUES (
        v_team_id,
        'TEAM_MATCH',
        COALESCE(p_match_date, NOW()),
        NULLIF(TRIM(p_venue), ''),
        v_status,
        p_total_overs,
        GREATEST(array_length(p_team_a_player_ids, 1), array_length(p_team_b_player_ids, 1)),
        p_bowling_allocation_rule,
        p_toss_decision
    ) RETURNING id INTO v_match_id;

    INSERT INTO public.gully_temporary_teams (
        gully_match_id, team_name, is_team_a, captain_player_id
    ) VALUES (
        v_match_id, TRIM(p_team_a_name), true, p_team_a_captain_id
    ) RETURNING id INTO v_temp_team_a_id;

    INSERT INTO public.gully_temporary_teams (
        gully_match_id, team_name, is_team_a, captain_player_id
    ) VALUES (
        v_match_id, TRIM(p_team_b_name), false, p_team_b_captain_id
    ) RETURNING id INTO v_temp_team_b_id;

    FOREACH v_pid IN ARRAY p_team_a_player_ids
    LOOP
        v_alloc := COALESCE((p_team_a_allocations->>v_pid::TEXT)::INT, v_default_alloc_a);
        IF p_bowling_allocation_rule = 'MAX_LIMIT' THEN
            v_alloc := GREATEST(1, v_alloc);
        ELSE
            v_alloc := GREATEST(0, v_alloc);
        END IF;
        INSERT INTO public.gully_match_players (
            gully_match_id, player_id, temporary_team_id, is_batter, is_bowler, allocated_overs
        ) VALUES (
            v_match_id, v_pid, v_temp_team_a_id, true, true, v_alloc
        );
    END LOOP;

    FOREACH v_pid IN ARRAY p_team_b_player_ids
    LOOP
        v_alloc := COALESCE((p_team_b_allocations->>v_pid::TEXT)::INT, v_default_alloc_b);
        IF p_bowling_allocation_rule = 'MAX_LIMIT' THEN
            v_alloc := GREATEST(1, v_alloc);
        ELSE
            v_alloc := GREATEST(0, v_alloc);
        END IF;
        INSERT INTO public.gully_match_players (
            gully_match_id, player_id, temporary_team_id, is_batter, is_bowler, allocated_overs
        ) VALUES (
            v_match_id, v_pid, v_temp_team_b_id, true, true, v_alloc
        );
    END LOOP;

    IF p_toss_winner_team IS NOT NULL THEN
        IF p_toss_winner_team = 'teamA' THEN
            v_toss_winner_id := v_temp_team_a_id;
        ELSE
            v_toss_winner_id := v_temp_team_b_id;
        END IF;

        UPDATE public.gully_matches
        SET toss_winner_team_id = v_toss_winner_id,
            toss_decision = p_toss_decision
        WHERE id = v_match_id;

        IF (p_toss_winner_team = 'teamA' AND p_toss_decision = 'BAT') OR (p_toss_winner_team = 'teamB' AND p_toss_decision = 'BOWL') THEN
            v_batting_temp_team_id := v_temp_team_a_id;
            v_bowling_temp_team_id := v_temp_team_b_id;
            v_batting_team_name := TRIM(p_team_a_name);
            v_bowling_team_name := TRIM(p_team_b_name);
            v_open_bowler_default := v_default_alloc_b;
        ELSE
            v_batting_temp_team_id := v_temp_team_b_id;
            v_bowling_temp_team_id := v_temp_team_a_id;
            v_batting_team_name := TRIM(p_team_b_name);
            v_bowling_team_name := TRIM(p_team_a_name);
            v_open_bowler_default := v_default_alloc_a;
        END IF;

        IF v_is_live THEN
            INSERT INTO public.gully_innings (
                gully_match_id,
                innings_number,
                batting_temp_team_id,
                bowling_temp_team_id,
                batting_team_name,
                bowling_team_name,
                status,
                current_striker_id,
                current_non_striker_id,
                current_bowler_id
            ) VALUES (
                v_match_id,
                1,
                v_batting_temp_team_id,
                v_bowling_temp_team_id,
                v_batting_team_name,
                v_bowling_team_name,
                'IN_PROGRESS',
                p_striker_id,
                p_non_striker_id,
                p_bowler_id
            ) RETURNING id INTO v_innings_id;

            INSERT INTO public.gully_batting_scorecards (
                innings_id, player_id, batting_order, not_out
            ) VALUES (
                v_innings_id, p_striker_id, 1, true
            );

            IF p_non_striker_id IS NOT NULL THEN
                INSERT INTO public.gully_batting_scorecards (
                    innings_id, player_id, batting_order, not_out
                ) VALUES (
                    v_innings_id, p_non_striker_id, 2, true
                );
            END IF;

            INSERT INTO public.gully_bowling_scorecards (
                innings_id, player_id, bowling_order, allocated_overs
            ) VALUES (
                v_innings_id,
                p_bowler_id,
                1,
                COALESCE(
                    (SELECT allocated_overs FROM public.gully_match_players WHERE gully_match_id = v_match_id AND player_id = p_bowler_id LIMIT 1),
                    v_open_bowler_default
                )
            );
        END IF;
    END IF;

    RETURN jsonb_build_object(
        'id', v_match_id,
        'status', v_status,
        'message', 'Gully team match created successfully'
    );
END;
$$;

-- 2. Fix rpc_gully_select_opening_players (fallback to ceil(total_overs / bowlers) instead of 1)
CREATE OR REPLACE FUNCTION public.rpc_gully_select_opening_players(
    p_match_id UUID,
    p_striker_id UUID,
    p_non_striker_id UUID,
    p_bowler_id UUID,
    p_innings_number INT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_match public.gully_matches%ROWTYPE;
    v_inn_num INT;
    v_inn public.gully_innings%ROWTYPE;
    v_alloc INT;
    v_bowler_count INT := 1;
    v_default_alloc INT := 1;
BEGIN
    SELECT * INTO v_match FROM public.gully_matches WHERE id = p_match_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Gully match not found'; END IF;

    v_inn_num := COALESCE(p_innings_number, v_match.current_innings_number);

    SELECT * INTO v_inn FROM public.gully_innings
    WHERE gully_match_id = p_match_id AND innings_number = v_inn_num FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Gully innings not found'; END IF;

    INSERT INTO public.gully_batting_scorecards (innings_id, player_id, batting_order, not_out)
    VALUES (v_inn.id, p_striker_id, 1, true)
    ON CONFLICT (innings_id, player_id) DO NOTHING;

    IF v_match.match_type != 'SINGLES_MATCH' AND p_non_striker_id IS NOT NULL THEN
        INSERT INTO public.gully_batting_scorecards (innings_id, player_id, batting_order, not_out)
        VALUES (v_inn.id, p_non_striker_id, 2, true)
        ON CONFLICT (innings_id, player_id) DO NOTHING;
    END IF;

    IF v_match.match_type = 'SINGLES_MATCH' THEN
        SELECT GREATEST(1, COUNT(*)) INTO v_bowler_count
        FROM public.gully_match_players
        WHERE gully_match_id = p_match_id AND is_bowler = true AND player_id != p_striker_id;
    ELSE
        SELECT GREATEST(1, COUNT(*)) INTO v_bowler_count
        FROM public.gully_match_players
        WHERE gully_match_id = p_match_id
          AND (v_inn.bowling_temp_team_id IS NULL OR temporary_team_id = v_inn.bowling_temp_team_id);
    END IF;

    v_default_alloc := GREATEST(1, CEIL(v_match.total_overs::FLOAT / GREATEST(1, v_bowler_count))::INT);

    SELECT allocated_overs INTO v_alloc
    FROM public.gully_match_players
    WHERE gully_match_id = p_match_id AND player_id = p_bowler_id
    LIMIT 1;

    INSERT INTO public.gully_bowling_scorecards (innings_id, player_id, bowling_order, allocated_overs)
    VALUES (v_inn.id, p_bowler_id, 1, COALESCE(v_alloc, v_default_alloc))
    ON CONFLICT (innings_id, player_id) DO NOTHING;

    UPDATE public.gully_innings SET
        current_striker_id = p_striker_id,
        current_non_striker_id = CASE WHEN v_match.match_type = 'SINGLES_MATCH' THEN null ELSE p_non_striker_id END,
        current_bowler_id = p_bowler_id,
        batter_id = CASE WHEN v_match.match_type = 'SINGLES_MATCH' THEN p_striker_id ELSE batter_id END,
        status = 'IN_PROGRESS',
        updated_at = now()
    WHERE id = v_inn.id;

    UPDATE public.gully_matches SET
        status = 'LIVE',
        current_innings_number = v_inn_num,
        updated_at = now()
    WHERE id = p_match_id;

    RETURN jsonb_build_object('success', true);
END;
$$;

-- 3. Fix rpc_gully_change_bowler (single-bowler consecutive allowance & over limit check)
CREATE OR REPLACE FUNCTION public.rpc_gully_change_bowler(
    p_match_id UUID,
    p_bowler_id UUID
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_match public.gully_matches%ROWTYPE;
    v_inn public.gully_innings%ROWTYPE;
    v_next_order INT;
    v_alloc INT;
    v_available_bowlers INT := 1;
    v_team_total_alloc INT := 0;
    v_default_alloc INT := 1;
    v_effective_alloc INT := 1;
    v_completed_overs INT := 0;
BEGIN
    SELECT * INTO v_match FROM public.gully_matches WHERE id = p_match_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Gully match not found'; END IF;

    SELECT * INTO v_inn FROM public.gully_innings
    WHERE gully_match_id = p_match_id AND innings_number = v_match.current_innings_number FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Innings not found'; END IF;

    IF v_match.match_type = 'SINGLES_MATCH' THEN
        SELECT COUNT(*), COALESCE(SUM(allocated_overs), 0)
        INTO v_available_bowlers, v_team_total_alloc
        FROM public.gully_match_players
        WHERE gully_match_id = p_match_id
          AND is_bowler = true
          AND (v_inn.batter_id IS NULL OR player_id != v_inn.batter_id);
    ELSE
        SELECT COUNT(*), COALESCE(SUM(allocated_overs), 0)
        INTO v_available_bowlers, v_team_total_alloc
        FROM public.gully_match_players
        WHERE gully_match_id = p_match_id
          AND (v_inn.bowling_temp_team_id IS NULL OR temporary_team_id = v_inn.bowling_temp_team_id);
    END IF;

    v_available_bowlers := GREATEST(1, v_available_bowlers);
    v_default_alloc := GREATEST(1, CEIL(v_match.total_overs::FLOAT / v_available_bowlers)::INT);

    IF v_available_bowlers > 1 AND v_inn.last_bowler_id = p_bowler_id THEN
        RAISE EXCEPTION 'The same bowler cannot bowl consecutive overs';
    END IF;

    SELECT allocated_overs INTO v_alloc
    FROM public.gully_match_players
    WHERE gully_match_id = p_match_id AND player_id = p_bowler_id
    LIMIT 1;

    v_alloc := COALESCE(v_alloc, v_default_alloc);

    -- Safety: in MAX_LIMIT mode, if total team allocation is below match total_overs
    -- (e.g., legacy matches created with 1 over per player), ensure fair capacity
    IF v_match.bowling_allocation_rule = 'MAX_LIMIT' AND v_team_total_alloc < v_match.total_overs THEN
        v_effective_alloc := GREATEST(v_alloc, v_default_alloc);
    ELSE
        v_effective_alloc := v_alloc;
    END IF;

    SELECT COALESCE(legal_balls, 0) / 6 INTO v_completed_overs
    FROM public.gully_bowling_scorecards
    WHERE innings_id = v_inn.id AND player_id = p_bowler_id;

    IF FOUND AND v_completed_overs >= v_effective_alloc THEN
        IF v_match.bowling_allocation_rule = 'EXACT' THEN
            RAISE EXCEPTION 'Bowler has already completed their allotted % over(s)', v_effective_alloc;
        ELSE
            -- In MAX_LIMIT mode, block only if another eligible non-consecutive bowler has overs left
            IF EXISTS (
                SELECT 1
                FROM public.gully_match_players mp
                LEFT JOIN public.gully_bowling_scorecards bc
                    ON bc.innings_id = v_inn.id AND bc.player_id = mp.player_id
                WHERE mp.gully_match_id = p_match_id
                  AND mp.player_id != p_bowler_id
                  AND (v_available_bowlers = 1 OR v_inn.last_bowler_id IS NULL OR mp.player_id != v_inn.last_bowler_id)
                  AND (
                      (v_match.match_type = 'SINGLES_MATCH' AND mp.is_bowler = true AND (v_inn.batter_id IS NULL OR mp.player_id != v_inn.batter_id))
                      OR (v_match.match_type != 'SINGLES_MATCH' AND (v_inn.bowling_temp_team_id IS NULL OR mp.temporary_team_id = v_inn.bowling_temp_team_id))
                  )
                  AND (COALESCE(bc.legal_balls, 0) / 6) < (
                      CASE
                          WHEN v_team_total_alloc < v_match.total_overs THEN GREATEST(COALESCE(mp.allocated_overs, v_default_alloc), v_default_alloc)
                          ELSE COALESCE(mp.allocated_overs, v_default_alloc)
                      END
                  )
            ) THEN
                RAISE EXCEPTION 'Bowler has reached their maximum % over(s) limit', v_effective_alloc;
            END IF;
        END IF;
    END IF;

    SELECT COALESCE(MAX(bowling_order), 0) + 1 INTO v_next_order
    FROM public.gully_bowling_scorecards WHERE innings_id = v_inn.id;

    INSERT INTO public.gully_bowling_scorecards (innings_id, player_id, bowling_order, allocated_overs)
    VALUES (v_inn.id, p_bowler_id, v_next_order, v_effective_alloc)
    ON CONFLICT (innings_id, player_id) DO UPDATE
    SET allocated_overs = GREATEST(public.gully_bowling_scorecards.allocated_overs, EXCLUDED.allocated_overs)
    WHERE v_match.bowling_allocation_rule = 'MAX_LIMIT' AND v_team_total_alloc < v_match.total_overs;

    UPDATE public.gully_innings SET
        current_bowler_id = p_bowler_id,
        updated_at = now()
    WHERE id = v_inn.id;

    RETURN jsonb_build_object('success', true, 'bowlerId', p_bowler_id);
END;
$$;

-- 4. Fix rpc_gully_score_delivery (strike rotation bug on odd runs)
CREATE OR REPLACE FUNCTION public.rpc_gully_score_delivery(p_match_id UUID, p_dto JSONB)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_match public.gully_matches%ROWTYPE;
    v_inn public.gully_innings%ROWTYPE;
    v_striker_id UUID;
    v_non_striker_id UUID;
    v_bowler_id UUID;
    v_prev_striker_id UUID;
    v_prev_non_striker_id UUID;
    v_prev_bowler_id UUID;
    v_extra_type extra_type;
    v_batter_runs INT;
    v_extra_runs INT;
    v_delivery_runs INT := 0;
    v_bowler_runs_conceded INT := 0;
    v_wide_penalty INT := 0;
    v_noball_penalty INT := 0;
    v_bye_runs INT := 0;
    v_leg_bye_runs INT := 0;
    v_penalty_runs INT := 0;
    v_is_legal_delivery BOOLEAN := true;
    v_is_wicket BOOLEAN := false;
    v_dismissal_type dismissal_type := null;
    v_dismissed_player_id UUID := null;
    v_fielder_id UUID := null;
    v_bowler_credited BOOLEAN := false;
    v_running_runs INT := 0;
    v_strike_rotated BOOLEAN := false;
    v_incoming_batter_id UUID := null;
    v_next_striker_id UUID;
    v_next_non_striker_id UUID;
    v_over_num INT;
    v_ball_num INT;
    v_new_legal_balls INT;
    v_is_over_complete BOOLEAN := false;
    v_over_conceded INT := 0;
    v_is_maiden BOOLEAN := false;
    v_is_singles BOOLEAN := false;
    v_delivery_id UUID;
    v_new_total_runs INT;
    v_new_wickets INT;
    v_striker_card public.gully_batting_scorecards%ROWTYPE;
    v_non_striker_card public.gully_batting_scorecards%ROWTYPE;
    v_bowler_card public.gully_bowling_scorecards%ROWTYPE;
    v_should_end_innings BOOLEAN := false;
    v_is_striker_dismissed BOOLEAN;
    v_is_really_out BOOLEAN;
    v_dismissal_text TEXT := null;
    v_bowler_name TEXT := '';
    v_fielder_name TEXT := '';
    v_team_players_count INT := 0;
    v_max_wickets INT := 1;
    v_is_all_out BOOLEAN := false;
    v_is_target_reached BOOLEAN := false;
    v_next_batting_order INT := 1;
    v_wickets_remaining INT := 0;
    v_runs_diff INT := 0;
    v_result_type public.match_result_type;
    v_result_desc TEXT;
    v_winner_name TEXT;
BEGIN
    SELECT * INTO v_match FROM public.gully_matches WHERE id = p_match_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Gully match not found'; END IF;
    IF v_match.status = 'COMPLETED' THEN RAISE EXCEPTION 'Gully match is already completed'; END IF;

    v_is_singles := (v_match.match_type = 'SINGLES_MATCH');

    SELECT * INTO v_inn FROM public.gully_innings
    WHERE gully_match_id = p_match_id AND innings_number = v_match.current_innings_number FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Current gully innings not found'; END IF;
    IF v_inn.status != 'IN_PROGRESS' THEN RAISE EXCEPTION 'Current gully innings is not in progress'; END IF;

    v_striker_id := v_inn.current_striker_id;
    v_non_striker_id := v_inn.current_non_striker_id;
    v_bowler_id := v_inn.current_bowler_id;

    IF v_striker_id IS NULL OR v_bowler_id IS NULL THEN
        RAISE EXCEPTION 'Striker and bowler must be set before scoring';
    END IF;
    IF NOT v_is_singles AND v_non_striker_id IS NULL THEN
        RAISE EXCEPTION 'Non-striker must be set in Team Match mode';
    END IF;

    v_prev_striker_id := v_striker_id;
    v_prev_non_striker_id := v_non_striker_id;
    v_prev_bowler_id := v_bowler_id;

    v_extra_type := COALESCE((p_dto->>'extraType')::extra_type, 'NONE'::extra_type);
    v_batter_runs := COALESCE((p_dto->>'batterRuns')::int, 0);
    v_extra_runs := COALESCE((p_dto->>'extraRuns')::int, 0);
    v_is_legal_delivery := (v_extra_type != 'WIDE' AND v_extra_type != 'NO_BALL' AND v_extra_type != 'PENALTY');

    IF v_extra_type = 'NONE' THEN
        v_delivery_runs := v_batter_runs;
        v_bowler_runs_conceded := v_batter_runs;
        v_running_runs := v_batter_runs;
    ELSIF v_extra_type = 'WIDE' THEN
        v_wide_penalty := 1 + v_extra_runs;
        v_delivery_runs := v_wide_penalty;
        v_bowler_runs_conceded := v_wide_penalty;
        v_running_runs := GREATEST(0, v_extra_runs);
    ELSIF v_extra_type = 'NO_BALL' THEN
        v_noball_penalty := 1;
        v_delivery_runs := 1 + v_batter_runs + v_extra_runs;
        v_bowler_runs_conceded := 1 + v_batter_runs;
        v_running_runs := v_batter_runs + GREATEST(0, v_extra_runs);
    ELSIF v_extra_type = 'BYE' THEN
        v_bye_runs := v_extra_runs;
        v_delivery_runs := v_bye_runs;
        v_bowler_runs_conceded := 0;
        v_running_runs := v_bye_runs;
    ELSIF v_extra_type = 'LEG_BYE' THEN
        v_leg_bye_runs := v_extra_runs;
        v_delivery_runs := v_leg_bye_runs;
        v_bowler_runs_conceded := 0;
        v_running_runs := v_leg_bye_runs;
    ELSIF v_extra_type = 'PENALTY' THEN
        v_penalty_runs := CASE WHEN v_extra_runs > 0 THEN v_extra_runs ELSE 5 END;
        v_delivery_runs := v_penalty_runs;
        v_bowler_runs_conceded := 0;
        v_running_runs := 0;
    END IF;

    v_over_num := v_inn.legal_balls / 6;
    v_ball_num := (v_inn.legal_balls % 6) + 1;

    v_is_wicket := COALESCE((p_dto->>'isWicket')::boolean, false);
    IF v_is_wicket AND p_dto->>'dismissalType' IS NOT NULL THEN
        v_dismissal_type := (p_dto->>'dismissalType')::dismissal_type;
        v_bowler_credited := v_dismissal_type IN ('BOWLED', 'CAUGHT', 'LBW', 'STUMPED', 'HIT_WICKET');
        v_dismissed_player_id := (p_dto->>'dismissedPlayerId')::uuid;
        IF v_dismissed_player_id IS NULL THEN v_dismissed_player_id := v_striker_id; END IF;
    END IF;

    IF p_dto->>'fielderId' IS NOT NULL THEN v_fielder_id := (p_dto->>'fielderId')::uuid; END IF;
    IF p_dto->>'incomingBatterId' IS NOT NULL THEN v_incoming_batter_id := (p_dto->>'incomingBatterId')::uuid; END IF;

    -- Only apply runsCompletedBeforeDismissal when a wicket occurred
    IF v_is_wicket AND NULLIF(TRIM(p_dto->>'runsCompletedBeforeDismissal'), '') IS NOT NULL THEN
        v_running_runs := GREATEST(0, (p_dto->>'runsCompletedBeforeDismissal')::int);
    END IF;

    IF v_is_singles THEN
        v_strike_rotated := false;
        v_next_striker_id := v_prev_striker_id;
        v_next_non_striker_id := null;
    ELSE
        v_strike_rotated := (v_running_runs % 2 = 1);
        IF v_strike_rotated THEN
            v_next_striker_id := v_prev_non_striker_id;
            v_next_non_striker_id := v_prev_striker_id;
        ELSE
            v_next_striker_id := v_prev_striker_id;
            v_next_non_striker_id := v_prev_non_striker_id;
        END IF;

        IF v_is_wicket THEN
            IF v_dismissed_player_id = v_prev_striker_id THEN
                IF v_strike_rotated THEN v_next_non_striker_id := v_incoming_batter_id;
                ELSE v_next_striker_id := v_incoming_batter_id; END IF;
            ELSIF v_dismissed_player_id = v_prev_non_striker_id THEN
                IF v_strike_rotated THEN v_next_striker_id := v_incoming_batter_id;
                ELSE v_next_non_striker_id := v_incoming_batter_id; END IF;
            END IF;
        END IF;
    END IF;

    v_new_legal_balls := v_inn.legal_balls + (CASE WHEN v_is_legal_delivery THEN 1 ELSE 0 END);
    v_is_over_complete := v_is_legal_delivery AND (v_new_legal_balls % 6 = 0);

    IF v_is_over_complete THEN
        SELECT COALESCE(SUM(
            CASE
                WHEN extra_type = 'NONE' THEN batter_runs
                WHEN extra_type = 'WIDE' THEN 1 + extra_runs
                WHEN extra_type = 'NO_BALL' THEN 1 + batter_runs
                ELSE 0
            END
        ), 0) INTO v_over_conceded
        FROM public.gully_deliveries
        WHERE innings_id = v_inn.id AND over_number = v_over_num;

        IF (v_over_conceded + v_bowler_runs_conceded) = 0 THEN
            v_is_maiden := true;
        END IF;

        IF NOT v_is_singles THEN
            DECLARE v_tmp UUID := v_next_striker_id; BEGIN
                v_next_striker_id := v_next_non_striker_id;
                v_next_non_striker_id := v_tmp;
            END;
        END IF;
    END IF;

    INSERT INTO public.gully_deliveries (
        innings_id, over_number, ball_number, striker_id, non_striker_id, bowler_id,
        batter_runs, extra_runs, extra_type, total_runs, is_legal_delivery, is_wicket,
        dismissal_type, dismissed_player_id, fielder_id, bowler_credited,
        runs_completed_before_dismissal, strike_rotated, incoming_batter_id,
        prev_striker_id, prev_non_striker_id, prev_bowler_id
    ) VALUES (
        v_inn.id, v_over_num, v_ball_num, v_striker_id, v_non_striker_id, v_bowler_id,
        v_batter_runs, v_extra_runs, v_extra_type, v_delivery_runs, v_is_legal_delivery, v_is_wicket,
        v_dismissal_type, v_dismissed_player_id, v_fielder_id, v_bowler_credited,
        COALESCE(NULLIF(TRIM(p_dto->>'runsCompletedBeforeDismissal'), '')::int, 0), v_strike_rotated, v_incoming_batter_id,
        v_prev_striker_id, v_prev_non_striker_id, v_prev_bowler_id
    ) RETURNING id INTO v_delivery_id;

    v_new_total_runs := v_inn.total_runs + v_delivery_runs;
    v_new_wickets := v_inn.wickets + (CASE WHEN v_is_wicket THEN 1 ELSE 0 END);

    IF v_is_wicket AND v_dismissed_player_id IS NOT NULL AND v_dismissal_type IS NOT NULL THEN
        INSERT INTO public.gully_wickets (
            innings_id, delivery_id, player_id, dismissal_type, bowler_credited,
            bowler_id, fielder_id, over_ball_text, team_runs_at_fall, wicket_number
        ) VALUES (
            v_inn.id, v_delivery_id, v_dismissed_player_id, v_dismissal_type, v_bowler_credited,
            CASE WHEN v_bowler_credited THEN v_bowler_id ELSE null END, v_fielder_id,
            v_over_num::text || '.' || v_ball_num::text, v_new_total_runs, v_new_wickets
        );
    END IF;

    SELECT player_name INTO v_bowler_name FROM public.players WHERE id = v_bowler_id;
    IF v_fielder_id IS NOT NULL THEN
        SELECT player_name INTO v_fielder_name FROM public.players WHERE id = v_fielder_id;
    END IF;

    SELECT * INTO v_striker_card FROM public.gully_batting_scorecards
    WHERE innings_id = v_inn.id AND player_id = v_striker_id FOR UPDATE;

    IF FOUND THEN
        v_is_striker_dismissed := v_is_wicket AND v_dismissed_player_id = v_striker_id;
        v_is_really_out := CASE
            WHEN v_is_singles THEN (v_is_striker_dismissed AND v_match.singles_dismissal_rule = 'LAST_WICKET_ENDS_INNINGS')
            ELSE v_is_striker_dismissed
        END;

        IF v_is_striker_dismissed THEN
            v_dismissal_text := CASE
                WHEN v_dismissal_type = 'BOWLED' THEN 'b ' || COALESCE(v_bowler_name, '')
                WHEN v_dismissal_type = 'CAUGHT' THEN 'c ' || COALESCE(NULLIF(v_fielder_name, ''), 'sub') || ' b ' || COALESCE(v_bowler_name, '')
                WHEN v_dismissal_type = 'LBW' THEN 'lbw b ' || COALESCE(v_bowler_name, '')
                WHEN v_dismissal_type = 'STUMPED' THEN 'st ' || COALESCE(NULLIF(v_fielder_name, ''), 'wk') || ' b ' || COALESCE(v_bowler_name, '')
                WHEN v_dismissal_type = 'RUN_OUT' THEN 'run out (' || COALESCE(NULLIF(v_fielder_name, ''), 'sub') || ')'
                WHEN v_dismissal_type = 'HIT_WICKET' THEN 'hit wicket b ' || COALESCE(v_bowler_name, '')
                ELSE v_dismissal_type::text
            END;
        END IF;

        UPDATE public.gully_batting_scorecards SET
            runs = runs + (CASE WHEN v_extra_type IN ('NONE', 'NO_BALL') THEN v_batter_runs ELSE 0 END),
            balls = balls + (CASE WHEN v_is_legal_delivery OR v_extra_type = 'NO_BALL' THEN 1 ELSE 0 END),
            fours = fours + (CASE WHEN v_batter_runs = 4 THEN 1 ELSE 0 END),
            sixes = sixes + (CASE WHEN v_batter_runs = 6 THEN 1 ELSE 0 END),
            strike_rate = public.calc_strike_rate(
                runs + (CASE WHEN v_extra_type IN ('NONE', 'NO_BALL') THEN v_batter_runs ELSE 0 END),
                balls + (CASE WHEN v_is_legal_delivery OR v_extra_type = 'NO_BALL' THEN 1 ELSE 0 END)
            ),
            not_out = CASE WHEN v_is_really_out THEN false ELSE not_out END,
            dismissal_type = CASE WHEN v_is_striker_dismissed THEN v_dismissal_type ELSE dismissal_type END,
            dismissal_text = CASE WHEN v_is_striker_dismissed THEN v_dismissal_text ELSE dismissal_text END,
            bowler_id = CASE WHEN v_is_striker_dismissed AND v_bowler_credited THEN v_bowler_id ELSE bowler_id END,
            fielder_id = CASE WHEN v_is_striker_dismissed THEN v_fielder_id ELSE fielder_id END,
            updated_at = now()
        WHERE id = v_striker_card.id;
    END IF;

    -- Non-striker dismissal in Team Match
    IF NOT v_is_singles AND v_is_wicket AND v_dismissed_player_id = v_non_striker_id AND v_non_striker_id IS NOT NULL THEN
        SELECT * INTO v_non_striker_card FROM public.gully_batting_scorecards
        WHERE innings_id = v_inn.id AND player_id = v_non_striker_id FOR UPDATE;
        IF FOUND THEN
            UPDATE public.gully_batting_scorecards SET
                not_out = false,
                dismissal_type = v_dismissal_type,
                dismissal_text = 'run out (' || COALESCE(NULLIF(v_fielder_name, ''), 'sub') || ')',
                fielder_id = v_fielder_id,
                updated_at = now()
            WHERE id = v_non_striker_card.id;
        END IF;
    END IF;

    -- Create Batting Scorecard for incoming batter in Team Match
    IF NOT v_is_singles AND v_incoming_batter_id IS NOT NULL THEN
        SELECT COALESCE(MAX(batting_order), 0) + 1 INTO v_next_batting_order
        FROM public.gully_batting_scorecards WHERE innings_id = v_inn.id;

        INSERT INTO public.gully_batting_scorecards (innings_id, player_id, batting_order, not_out)
        VALUES (v_inn.id, v_incoming_batter_id, v_next_batting_order, true)
        ON CONFLICT (innings_id, player_id) DO NOTHING;
    END IF;

    SELECT * INTO v_bowler_card FROM public.gully_bowling_scorecards
    WHERE innings_id = v_inn.id AND player_id = v_bowler_id FOR UPDATE;

    IF FOUND THEN
        UPDATE public.gully_bowling_scorecards SET
            legal_balls = legal_balls + (CASE WHEN v_is_legal_delivery THEN 1 ELSE 0 END),
            overs_text = public.balls_to_overs_text(legal_balls + (CASE WHEN v_is_legal_delivery THEN 1 ELSE 0 END)),
            maidens = maidens + (CASE WHEN v_is_maiden THEN 1 ELSE 0 END),
            runs_conceded = runs_conceded + v_bowler_runs_conceded,
            wickets = wickets + (CASE WHEN v_is_wicket AND v_bowler_credited THEN 1 ELSE 0 END),
            economy = public.calc_economy(
                runs_conceded + v_bowler_runs_conceded,
                legal_balls + (CASE WHEN v_is_legal_delivery THEN 1 ELSE 0 END)
            ),
            wides = wides + (CASE WHEN v_extra_type = 'WIDE' THEN 1 ELSE 0 END),
            no_balls = no_balls + (CASE WHEN v_extra_type = 'NO_BALL' THEN 1 ELSE 0 END),
            updated_at = now()
        WHERE id = v_bowler_card.id;
    END IF;

    -- Completion check
    IF v_is_singles THEN
        IF v_is_wicket AND v_match.singles_dismissal_rule = 'LAST_WICKET_ENDS_INNINGS' THEN
            v_should_end_innings := true;
        ELSIF v_new_legal_balls >= (v_match.total_overs * 6) THEN
            v_should_end_innings := true;
        END IF;
    ELSE
        SELECT COUNT(*) INTO v_team_players_count
        FROM public.gully_match_players
        WHERE gully_match_id = p_match_id
          AND (v_inn.batting_temp_team_id IS NULL OR temporary_team_id = v_inn.batting_temp_team_id);

        v_max_wickets := GREATEST(1, v_team_players_count - 1);
        v_is_all_out := (v_new_wickets >= v_max_wickets);
        v_is_target_reached := (v_inn.target_runs IS NOT NULL AND v_new_total_runs >= v_inn.target_runs);

        IF v_is_target_reached OR v_is_all_out OR v_new_legal_balls >= (v_match.total_overs * 6) THEN
            v_should_end_innings := true;
        END IF;
    END IF;

    UPDATE public.gully_innings SET
        total_runs = v_new_total_runs,
        wickets = v_new_wickets,
        legal_balls = v_new_legal_balls,
        overs_completed_text = public.balls_to_overs_text(v_new_legal_balls),
        wides = wides + v_wide_penalty,
        no_balls = no_balls + (CASE WHEN v_extra_type = 'NO_BALL' THEN 1 ELSE 0 END),
        byes = byes + v_bye_runs,
        leg_byes = leg_byes + v_leg_bye_runs,
        penalty_runs = penalty_runs + v_penalty_runs,
        current_striker_id = CASE WHEN v_should_end_innings THEN null ELSE v_next_striker_id END,
        current_non_striker_id = CASE WHEN v_should_end_innings THEN null ELSE v_next_non_striker_id END,
        current_bowler_id = CASE WHEN v_is_over_complete OR v_should_end_innings THEN null ELSE v_bowler_id END,
        last_bowler_id = CASE WHEN v_is_over_complete THEN v_bowler_id ELSE last_bowler_id END,
        status = CASE WHEN v_should_end_innings THEN 'COMPLETED'::innings_status ELSE 'IN_PROGRESS'::innings_status END,
        updated_at = now()
    WHERE id = v_inn.id;

    -- Team Match Innings 1 -> Innings 2 & Match Completion
    IF NOT v_is_singles AND v_should_end_innings THEN
        IF v_inn.innings_number = 1 THEN
            INSERT INTO public.gully_innings (
                gully_match_id,
                innings_number,
                round_number,
                batting_temp_team_id,
                bowling_temp_team_id,
                batting_team_name,
                bowling_team_name,
                target_runs,
                status
            ) VALUES (
                p_match_id,
                2,
                1,
                v_inn.bowling_temp_team_id,
                v_inn.batting_temp_team_id,
                v_inn.bowling_team_name,
                v_inn.batting_team_name,
                v_new_total_runs + 1,
                'IN_PROGRESS'
            ) ON CONFLICT (gully_match_id, innings_number) DO NOTHING;

            UPDATE public.gully_matches SET
                current_innings_number = 2,
                updated_at = now()
            WHERE id = p_match_id;
        ELSIF v_inn.innings_number = 2 THEN
            IF v_is_target_reached THEN
                v_wickets_remaining := GREATEST(0, v_max_wickets - v_new_wickets);
                v_result_type := 'WIN_WICKETS'::public.match_result_type;
                v_winner_name := v_inn.batting_team_name;
                v_result_desc := v_inn.batting_team_name || ' won by ' || v_wickets_remaining || ' wicket' || (CASE WHEN v_wickets_remaining = 1 THEN '' ELSE 's' END);
            ELSIF v_inn.target_runs IS NOT NULL AND v_new_total_runs = (v_inn.target_runs - 1) THEN
                v_result_type := 'TIE'::public.match_result_type;
                v_winner_name := null;
                v_result_desc := 'Match tied';
            ELSE
                v_runs_diff := GREATEST(0, COALESCE(v_inn.target_runs - 1, 0) - v_new_total_runs);
                v_result_type := 'WIN_RUNS'::public.match_result_type;
                v_winner_name := v_inn.bowling_team_name;
                v_result_desc := v_inn.bowling_team_name || ' won by ' || v_runs_diff || ' run' || (CASE WHEN v_runs_diff = 1 THEN '' ELSE 's' END);
            END IF;

            UPDATE public.gully_matches SET
                status = 'COMPLETED'::public.match_status,
                result_type = v_result_type,
                result_description = v_result_desc,
                winner_name = v_winner_name,
                updated_at = now()
            WHERE id = p_match_id;
        END IF;
    END IF;

    RETURN jsonb_build_object(
        'success', true,
        'deliveryId', v_delivery_id,
        'totalRuns', v_new_total_runs,
        'wickets', v_new_wickets,
        'overs', public.balls_to_overs_text(v_new_legal_balls),
        'isOverComplete', v_is_over_complete,
        'inningsCompleted', v_should_end_innings
    );
END;
$$;

-- 5. Fix rpc_score_delivery (strike rotation bug on odd runs for all international formats)
CREATE OR REPLACE FUNCTION public.rpc_score_delivery(p_match_id UUID, p_dto JSONB)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_match public.matches%ROWTYPE;
    v_inn public.innings%ROWTYPE;
    v_striker_id UUID;
    v_non_striker_id UUID;
    v_bowler_id UUID;
    v_prev_striker_id UUID;
    v_prev_non_striker_id UUID;
    v_prev_bowler_id UUID;
    v_extra_type extra_type;
    v_batter_runs INT;
    v_extra_runs INT;
    v_delivery_runs INT := 0;
    v_bowler_runs_conceded INT := 0;
    v_wide_penalty INT := 0;
    v_noball_penalty INT := 0;
    v_bye_runs INT := 0;
    v_leg_bye_runs INT := 0;
    v_penalty_runs INT := 0;
    v_is_legal_delivery BOOLEAN := true;
    v_is_wicket BOOLEAN := false;
    v_dismissal_type dismissal_type := null;
    v_dismissed_player_id UUID := null;
    v_fielder_id UUID := null;
    v_bowler_credited BOOLEAN := false;
    v_running_runs INT := 0;
    v_strike_rotated BOOLEAN := false;
    v_incoming_batter_id UUID := null;
    v_next_striker_id UUID;
    v_next_non_striker_id UUID;
    v_over_num INT;
    v_ball_num INT;
    v_new_legal_balls INT;
    v_is_over_complete BOOLEAN := false;
    v_over_conceded INT := 0;
    v_is_maiden BOOLEAN := false;
    v_delivery_id UUID;
    v_new_total_runs INT;
    v_new_wickets INT;
    v_striker_card public.batting_scorecards%ROWTYPE;
    v_non_striker_card public.batting_scorecards%ROWTYPE;
    v_bowler_card public.bowling_scorecards%ROWTYPE;
    v_max_overs INT := null;
    v_should_end_innings BOOLEAN := false;
    v_is_striker_dismissed BOOLEAN;
    v_dismissal_text TEXT := null;
    v_bowler_name TEXT := '';
    v_fielder_name TEXT := '';
    v_next_batting_order INT := 1;
    v_xi_count INT := 0;
    v_max_wickets INT := 10;
    v_is_target_reached BOOLEAN := false;
    v_chasing_name TEXT;
    v_defending_name TEXT;
    v_wickets_rem INT := 0;
    v_runs_diff INT := 0;
    v_result_type public.match_result_type;
    v_result_desc TEXT;
    v_winner_id UUID := null;
BEGIN
    SELECT * INTO v_match FROM public.matches WHERE id = p_match_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Match not found'; END IF;
    IF v_match.status = 'COMPLETED' THEN RAISE EXCEPTION 'Match is already completed'; END IF;

    SELECT * INTO v_inn FROM public.innings
    WHERE match_id = p_match_id AND innings_number = v_match.current_innings_number FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Current innings not found'; END IF;
    IF v_inn.status != 'IN_PROGRESS' THEN RAISE EXCEPTION 'Current innings is not in progress'; END IF;

    v_striker_id := v_inn.current_striker_id;
    v_non_striker_id := v_inn.current_non_striker_id;
    v_bowler_id := v_inn.current_bowler_id;

    IF v_striker_id IS NULL OR v_non_striker_id IS NULL OR v_bowler_id IS NULL THEN
        RAISE EXCEPTION 'Striker, non-striker, and bowler must be set before scoring';
    END IF;

    v_prev_striker_id := v_striker_id;
    v_prev_non_striker_id := v_non_striker_id;
    v_prev_bowler_id := v_bowler_id;

    v_extra_type := COALESCE((p_dto->>'extraType')::extra_type, 'NONE'::extra_type);
    v_batter_runs := COALESCE((p_dto->>'batterRuns')::int, 0);
    v_extra_runs := COALESCE((p_dto->>'extraRuns')::int, 0);
    v_is_legal_delivery := (v_extra_type != 'WIDE' AND v_extra_type != 'NO_BALL' AND v_extra_type != 'PENALTY');

    IF v_extra_type = 'NONE' THEN
        v_delivery_runs := v_batter_runs;
        v_bowler_runs_conceded := v_batter_runs;
        v_running_runs := v_batter_runs;
    ELSIF v_extra_type = 'WIDE' THEN
        v_wide_penalty := 1 + v_extra_runs;
        v_delivery_runs := v_wide_penalty;
        v_bowler_runs_conceded := v_wide_penalty;
        v_running_runs := GREATEST(0, v_extra_runs);
    ELSIF v_extra_type = 'NO_BALL' THEN
        v_noball_penalty := 1;
        v_delivery_runs := 1 + v_batter_runs + v_extra_runs;
        v_bowler_runs_conceded := 1 + v_batter_runs;
        v_running_runs := v_batter_runs + GREATEST(0, v_extra_runs);
    ELSIF v_extra_type = 'BYE' THEN
        v_bye_runs := v_extra_runs;
        v_delivery_runs := v_bye_runs;
        v_bowler_runs_conceded := 0;
        v_running_runs := v_bye_runs;
    ELSIF v_extra_type = 'LEG_BYE' THEN
        v_leg_bye_runs := v_extra_runs;
        v_delivery_runs := v_leg_bye_runs;
        v_bowler_runs_conceded := 0;
        v_running_runs := v_leg_bye_runs;
    ELSIF v_extra_type = 'PENALTY' THEN
        v_penalty_runs := CASE WHEN v_extra_runs > 0 THEN v_extra_runs ELSE 5 END;
        v_delivery_runs := v_penalty_runs;
        v_bowler_runs_conceded := 0;
        v_running_runs := 0;
    END IF;

    v_over_num := v_inn.legal_balls / 6;
    v_ball_num := (v_inn.legal_balls % 6) + 1;

    v_is_wicket := COALESCE((p_dto->>'isWicket')::boolean, false);
    IF v_is_wicket AND p_dto->>'dismissalType' IS NOT NULL THEN
        v_dismissal_type := (p_dto->>'dismissalType')::dismissal_type;
        v_bowler_credited := v_dismissal_type IN ('BOWLED', 'CAUGHT', 'LBW', 'STUMPED', 'HIT_WICKET');
        v_dismissed_player_id := (p_dto->>'dismissedPlayerId')::uuid;
        IF v_dismissed_player_id IS NULL OR (v_dismissed_player_id != v_striker_id AND v_dismissed_player_id != v_non_striker_id) THEN
            v_dismissed_player_id := v_striker_id;
        END IF;
    END IF;

    IF p_dto->>'fielderId' IS NOT NULL THEN
        v_fielder_id := (p_dto->>'fielderId')::uuid;
    END IF;
    IF p_dto->>'incomingBatterId' IS NOT NULL THEN
        v_incoming_batter_id := (p_dto->>'incomingBatterId')::uuid;
    END IF;

    -- Only apply runsCompletedBeforeDismissal when a wicket occurred
    IF v_is_wicket AND NULLIF(TRIM(p_dto->>'runsCompletedBeforeDismissal'), '') IS NOT NULL THEN
        v_running_runs := GREATEST(0, (p_dto->>'runsCompletedBeforeDismissal')::int);
    END IF;

    v_strike_rotated := (v_running_runs % 2 = 1);
    IF v_strike_rotated THEN
        v_next_striker_id := v_prev_non_striker_id;
        v_next_non_striker_id := v_prev_striker_id;
    ELSE
        v_next_striker_id := v_prev_striker_id;
        v_next_non_striker_id := v_prev_non_striker_id;
    END IF;

    IF v_is_wicket THEN
        IF v_dismissed_player_id = v_prev_striker_id THEN
            IF v_strike_rotated THEN v_next_non_striker_id := v_incoming_batter_id;
            ELSE v_next_striker_id := v_incoming_batter_id; END IF;
        ELSIF v_dismissed_player_id = v_prev_non_striker_id THEN
            IF v_strike_rotated THEN v_next_striker_id := v_incoming_batter_id;
            ELSE v_next_non_striker_id := v_incoming_batter_id; END IF;
        END IF;
    END IF;

    v_new_legal_balls := v_inn.legal_balls + (CASE WHEN v_is_legal_delivery THEN 1 ELSE 0 END);
    v_is_over_complete := v_is_legal_delivery AND (v_new_legal_balls % 6 = 0);

    IF v_is_over_complete THEN
        SELECT COALESCE(SUM(
            CASE
                WHEN extra_type = 'NONE' THEN batter_runs
                WHEN extra_type = 'WIDE' THEN 1 + extra_runs
                WHEN extra_type = 'NO_BALL' THEN 1 + batter_runs
                ELSE 0
            END
        ), 0) INTO v_over_conceded
        FROM public.deliveries
        WHERE innings_id = v_inn.id AND over_number = v_over_num;

        IF (v_over_conceded + v_bowler_runs_conceded) = 0 THEN
            v_is_maiden := true;
        END IF;

        DECLARE v_tmp UUID := v_next_striker_id; BEGIN
            v_next_striker_id := v_next_non_striker_id;
            v_next_non_striker_id := v_tmp;
        END;
    END IF;

    INSERT INTO public.deliveries (
        innings_id, over_number, ball_number, striker_id, non_striker_id, bowler_id,
        batter_runs, extra_runs, extra_type, total_runs, is_legal_delivery, is_wicket,
        dismissal_type, dismissed_player_id, fielder_id, bowler_credited,
        runs_completed_before_dismissal, strike_rotated, incoming_batter_id,
        prev_striker_id, prev_non_striker_id, prev_bowler_id
    ) VALUES (
        v_inn.id, v_over_num, v_ball_num, v_striker_id, v_non_striker_id, v_bowler_id,
        v_batter_runs, v_extra_runs, v_extra_type, v_delivery_runs, v_is_legal_delivery, v_is_wicket,
        v_dismissal_type, v_dismissed_player_id, v_fielder_id, v_bowler_credited,
        COALESCE(NULLIF(TRIM(p_dto->>'runsCompletedBeforeDismissal'), '')::int, 0), v_strike_rotated, v_incoming_batter_id,
        v_prev_striker_id, v_prev_non_striker_id, v_prev_bowler_id
    ) RETURNING id INTO v_delivery_id;

    v_new_total_runs := v_inn.total_runs + v_delivery_runs;
    v_new_wickets := v_inn.wickets + (CASE WHEN v_is_wicket THEN 1 ELSE 0 END);

    IF v_is_wicket AND v_dismissed_player_id IS NOT NULL AND v_dismissal_type IS NOT NULL THEN
        INSERT INTO public.wickets (
            innings_id, delivery_id, player_id, dismissal_type, bowler_credited,
            bowler_id, fielder_id, over_ball_text, team_runs_at_fall, wicket_number
        ) VALUES (
            v_inn.id, v_delivery_id, v_dismissed_player_id, v_dismissal_type, v_bowler_credited,
            CASE WHEN v_bowler_credited THEN v_bowler_id ELSE null END, v_fielder_id,
            v_over_num::text || '.' || v_ball_num::text, v_new_total_runs, v_new_wickets
        );
    END IF;

    SELECT player_name INTO v_bowler_name FROM public.players WHERE id = v_bowler_id;
    IF v_fielder_id IS NOT NULL THEN
        SELECT player_name INTO v_fielder_name FROM public.players WHERE id = v_fielder_id;
    END IF;

    SELECT * INTO v_striker_card FROM public.batting_scorecards
    WHERE innings_id = v_inn.id AND player_id = v_striker_id FOR UPDATE;

    IF FOUND THEN
        v_is_striker_dismissed := v_is_wicket AND v_dismissed_player_id = v_striker_id;
        IF v_is_striker_dismissed THEN
            v_dismissal_text := CASE
                WHEN v_dismissal_type = 'BOWLED' THEN 'b ' || COALESCE(v_bowler_name, '')
                WHEN v_dismissal_type = 'CAUGHT' THEN 'c ' || COALESCE(NULLIF(v_fielder_name, ''), 'sub') || ' b ' || COALESCE(v_bowler_name, '')
                WHEN v_dismissal_type = 'LBW' THEN 'lbw b ' || COALESCE(v_bowler_name, '')
                WHEN v_dismissal_type = 'STUMPED' THEN 'st ' || COALESCE(NULLIF(v_fielder_name, ''), 'wk') || ' b ' || COALESCE(v_bowler_name, '')
                WHEN v_dismissal_type = 'RUN_OUT' THEN 'run out (' || COALESCE(NULLIF(v_fielder_name, ''), 'sub') || ')'
                WHEN v_dismissal_type = 'HIT_WICKET' THEN 'hit wicket b ' || COALESCE(v_bowler_name, '')
                ELSE v_dismissal_type::text
            END;
        END IF;

        UPDATE public.batting_scorecards SET
            runs = runs + (CASE WHEN v_extra_type IN ('NONE', 'NO_BALL') THEN v_batter_runs ELSE 0 END),
            balls = balls + (CASE WHEN v_is_legal_delivery OR v_extra_type = 'NO_BALL' THEN 1 ELSE 0 END),
            fours = fours + (CASE WHEN v_batter_runs = 4 THEN 1 ELSE 0 END),
            sixes = sixes + (CASE WHEN v_batter_runs = 6 THEN 1 ELSE 0 END),
            strike_rate = public.calc_strike_rate(
                runs + (CASE WHEN v_extra_type IN ('NONE', 'NO_BALL') THEN v_batter_runs ELSE 0 END),
                balls + (CASE WHEN v_is_legal_delivery OR v_extra_type = 'NO_BALL' THEN 1 ELSE 0 END)
            ),
            not_out = CASE WHEN v_is_striker_dismissed THEN false ELSE not_out END,
            dismissal_type = CASE WHEN v_is_striker_dismissed THEN v_dismissal_type ELSE dismissal_type END,
            dismissal_text = CASE WHEN v_is_striker_dismissed THEN v_dismissal_text ELSE dismissal_text END,
            bowler_id = CASE WHEN v_is_striker_dismissed AND v_bowler_credited THEN v_bowler_id ELSE bowler_id END,
            fielder_id = CASE WHEN v_is_striker_dismissed THEN v_fielder_id ELSE fielder_id END,
            updated_at = now()
        WHERE id = v_striker_card.id;
    END IF;

    IF v_is_wicket AND v_dismissed_player_id = v_non_striker_id THEN
        SELECT * INTO v_non_striker_card FROM public.batting_scorecards
        WHERE innings_id = v_inn.id AND player_id = v_non_striker_id FOR UPDATE;
        IF FOUND THEN
            UPDATE public.batting_scorecards SET
                not_out = false,
                dismissal_type = v_dismissal_type,
                dismissal_text = 'run out (' || COALESCE(NULLIF(v_fielder_name, ''), 'sub') || ')',
                fielder_id = v_fielder_id,
                updated_at = now()
            WHERE id = v_non_striker_card.id;
        END IF;
    END IF;

    IF v_is_wicket AND v_incoming_batter_id IS NOT NULL THEN
        SELECT COALESCE(MAX(batting_order), 0) + 1 INTO v_next_batting_order
        FROM public.batting_scorecards WHERE innings_id = v_inn.id;

        INSERT INTO public.batting_scorecards (innings_id, player_id, batting_order, not_out)
        VALUES (v_inn.id, v_incoming_batter_id, v_next_batting_order, true)
        ON CONFLICT (innings_id, player_id) DO NOTHING;
    END IF;

    SELECT * INTO v_bowler_card FROM public.bowling_scorecards
    WHERE innings_id = v_inn.id AND player_id = v_bowler_id FOR UPDATE;

    IF FOUND THEN
        UPDATE public.bowling_scorecards SET
            legal_balls = legal_balls + (CASE WHEN v_is_legal_delivery THEN 1 ELSE 0 END),
            overs_text = public.balls_to_overs_text(legal_balls + (CASE WHEN v_is_legal_delivery THEN 1 ELSE 0 END)),
            maidens = maidens + (CASE WHEN v_is_maiden THEN 1 ELSE 0 END),
            runs_conceded = runs_conceded + v_bowler_runs_conceded,
            wickets = wickets + (CASE WHEN v_is_wicket AND v_bowler_credited THEN 1 ELSE 0 END),
            economy = public.calc_economy(
                runs_conceded + v_bowler_runs_conceded,
                legal_balls + (CASE WHEN v_is_legal_delivery THEN 1 ELSE 0 END)
            ),
            wides = wides + (CASE WHEN v_extra_type = 'WIDE' THEN 1 ELSE 0 END),
            no_balls = no_balls + (CASE WHEN v_extra_type = 'NO_BALL' THEN 1 ELSE 0 END),
            updated_at = now()
        WHERE id = v_bowler_card.id;
    END IF;

    v_max_overs := CASE v_match.format
        WHEN 'T10' THEN 10
        WHEN 'T20' THEN 20
        WHEN 'ODI' THEN 50
        ELSE null
    END;

    SELECT COUNT(*) INTO v_xi_count
    FROM public.match_players
    WHERE match_id = p_match_id AND team_id = v_inn.batting_team_id AND is_playing_xi = true;

    v_max_wickets := CASE WHEN v_xi_count > 1 THEN v_xi_count - 1 ELSE 10 END;
    v_is_target_reached := (v_inn.target_runs IS NOT NULL AND v_new_total_runs >= v_inn.target_runs);

    IF v_is_target_reached THEN
        v_should_end_innings := true;
    ELSIF v_new_wickets >= v_max_wickets THEN
        v_should_end_innings := true;
    ELSIF v_max_overs IS NOT NULL AND v_new_legal_balls >= (v_max_overs * 6) THEN
        v_should_end_innings := true;
    END IF;

    UPDATE public.innings SET
        total_runs = v_new_total_runs,
        wickets = v_new_wickets,
        legal_balls = v_new_legal_balls,
        overs_completed_text = public.balls_to_overs_text(v_new_legal_balls),
        wides = wides + v_wide_penalty,
        no_balls = no_balls + (CASE WHEN v_extra_type = 'NO_BALL' THEN 1 ELSE 0 END),
        byes = byes + v_bye_runs,
        leg_byes = leg_byes + v_leg_bye_runs,
        penalty_runs = penalty_runs + v_penalty_runs,
        current_striker_id = CASE WHEN v_should_end_innings THEN null ELSE v_next_striker_id END,
        current_non_striker_id = CASE WHEN v_should_end_innings THEN null ELSE v_next_non_striker_id END,
        current_bowler_id = CASE WHEN v_is_over_complete OR v_should_end_innings THEN null ELSE v_bowler_id END,
        last_bowler_id = CASE WHEN v_is_over_complete THEN v_bowler_id ELSE last_bowler_id END,
        status = CASE WHEN v_should_end_innings THEN 'COMPLETED'::innings_status ELSE 'IN_PROGRESS'::innings_status END,
        updated_at = now()
    WHERE id = v_inn.id;

    IF v_match.format != 'TEST' THEN
        IF v_inn.innings_number = 1 AND v_should_end_innings THEN
            INSERT INTO public.innings (
                match_id, innings_number, batting_team_id, bowling_team_id, target_runs, status
            ) VALUES (
                p_match_id, 2, v_inn.bowling_team_id, v_inn.batting_team_id, v_new_total_runs + 1, 'IN_PROGRESS'
            ) ON CONFLICT (match_id, innings_number) DO NOTHING;

            UPDATE public.matches SET
                current_innings_number = 2,
                updated_at = now()
            WHERE id = p_match_id;
        ELSIF v_inn.innings_number = 2 AND v_should_end_innings THEN
            SELECT team_name INTO v_chasing_name FROM public.teams WHERE id = v_inn.batting_team_id;
            SELECT team_name INTO v_defending_name FROM public.teams WHERE id = v_inn.bowling_team_id;

            IF v_is_target_reached THEN
                v_wickets_rem := GREATEST(0, v_max_wickets - v_new_wickets);
                v_result_type := 'WIN_WICKETS'::public.match_result_type;
                v_winner_id := v_inn.batting_team_id;
                v_result_desc := COALESCE(v_chasing_name, 'Chasing team') || ' won by ' || v_wickets_rem || ' wicket' || (CASE WHEN v_wickets_rem = 1 THEN '' ELSE 's' END);
            ELSIF v_inn.target_runs IS NOT NULL AND v_new_total_runs = (v_inn.target_runs - 1) THEN
                v_result_type := 'TIE'::public.match_result_type;
                v_winner_id := null;
                v_result_desc := 'Match tied';
            ELSE
                v_runs_diff := GREATEST(0, COALESCE(v_inn.target_runs - 1, 0) - v_new_total_runs);
                v_result_type := 'WIN_RUNS'::public.match_result_type;
                v_winner_id := v_inn.bowling_team_id;
                v_result_desc := COALESCE(v_defending_name, 'Defending team') || ' won by ' || v_runs_diff || ' run' || (CASE WHEN v_runs_diff = 1 THEN '' ELSE 's' END);
            END IF;

            UPDATE public.matches SET
                status = 'COMPLETED'::public.match_status,
                result_type = v_result_type,
                result_description = v_result_desc,
                winner_id = v_winner_id,
                updated_at = now()
            WHERE id = p_match_id;
        END IF;
    ELSE
        UPDATE public.matches SET
            day_overs = CASE WHEN v_is_over_complete THEN day_overs + 1 ELSE day_overs END,
            session_overs = CASE WHEN v_is_over_complete THEN session_overs + 1 ELSE session_overs END,
            updated_at = now()
        WHERE id = p_match_id;
    END IF;

    RETURN jsonb_build_object(
        'success', true,
        'deliveryId', v_delivery_id,
        'totalRuns', v_new_total_runs,
        'wickets', v_new_wickets,
        'overs', public.balls_to_overs_text(v_new_legal_balls),
        'isOverComplete', v_is_over_complete,
        'inningsCompleted', v_should_end_innings
    );
END;
$$;
