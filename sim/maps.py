"""OutguardX maps as data, for hive v2 (18 Nov 2026). Integer room ids; moves A=0 R=1 S=2 H=3.

A Map holds: room names, per-room {move: destination} (H = stay, implicit, illegal on the stairs),
exits, start room, Guard 1 patrol cycle, Guard 3 interior patrol, Guard 2 home. Everything else is
derived: guard graph (undirected over the move edges), REACH, DIST, stairs, player distance to exit.

Rules checked at construction (assert):
  - non-exit rooms are ids 0..7 (Guard 2's context pads rooms to 8)
  - every non-exit room has >= 3 legal moves (both maps pass; no special handling needed)
  - both patrols walk guard-graph edges (consecutive waypoints adjacent, cyclic)
"""
A, R, S, H = 0, 1, 2, 3


class Map:
    def __init__(self, name, room_names, moves, exits, start, g1_cycle, g3_patrol, g2_home):
        self.name = name
        self.room_names = tuple(room_names)
        self.N = len(room_names)
        self.moves = {r: dict(mv) for r, mv in moves.items()}
        self.exits = tuple(exits)
        self.start = start
        self.g1_cycle = tuple(g1_cycle)
        self.g3_patrol = tuple(g3_patrol)
        self.g2_home = g2_home
        # stairs = the non-exit room right below each exit (its A leads to the exit)
        self.stairs = tuple(sorted(r for r, mv in self.moves.items() if mv.get(A) in self.exits))
        adj = {r: set() for r in range(self.N)}
        for r, mv in self.moves.items():
            for d in mv.values():
                adj[r].add(d); adj[d].add(r)
        self.ADJ = adj
        self.REACH = {r: tuple(sorted(adj[r] | {r})) for r in range(self.N)}
        self.DIST = {t: self._bfs(t) for t in range(self.N)}
        self.NEAREST_EXIT = {r: min(self.exits, key=lambda e: (self.DIST[e][r], e)) for r in range(self.N)}
        self.PDIST = self._pdist()
        self._check()

    def _bfs(self, t):
        dist = {t: 0}; frontier = [t]
        while frontier:
            nxt = []
            for u in frontier:
                for v in sorted(self.ADJ[u]):
                    if v not in dist:
                        dist[v] = dist[u] + 1; nxt.append(v)
            frontier = nxt
        return dist

    def _pdist(self):
        """Player (directed) moves to the nearest exit."""
        d = {r: 99 for r in range(self.N)}
        for e in self.exits: d[e] = 0
        for _ in range(self.N + 2):
            for r, mv in self.moves.items():
                d[r] = min(d[r], 1 + min(d[x] for x in mv.values()))
        return d

    def _check(self):
        non_exit = [r for r in range(self.N) if r not in self.exits]
        assert sorted(self.moves) == non_exit, 'every non-exit room has a move table'
        assert all(r < 8 for r in non_exit), 'Guard 2 context needs non-exit rooms 0..7'
        for r in non_exit:
            assert self.legal_count(r) >= 3, f'{self.room_names[r]} has < 3 legal moves'
        for cyc in (self.g1_cycle, self.g3_patrol):
            for i, r in enumerate(cyc):
                assert cyc[(i + 1) % len(cyc)] in self.ADJ[r], 'patrol must walk guard edges'

    def dest(self, room, move):
        """Destination of `move` from `room`, or None if illegal."""
        if room in self.exits:
            return None
        if move == H:
            return None if room in self.stairs else room
        return self.moves[room].get(move)

    def legal_mask(self, room):
        return sum(1 << m for m in range(4) if self.dest(room, m) is not None)

    def legal_count(self, room):
        return bin(self.legal_mask(room)).count('1')


# ---------------------------------------------------------------- Map A "house" (= ref.MAP renamed)
CELL, HALL, KITCHEN, ENGINE, YARD, OFFICE, WSTAIRS, ESTAIRS, WGATE, EGATE = range(10)
HOUSE = Map(
    'house',
    ('Cell', 'Hall', 'Kitchen', 'Engine Room', 'Yard', 'Office', 'West Stairs', 'East Stairs',
     'West Gate', 'East Gate'),
    {
        CELL:    {A: HALL,    S: KITCHEN},
        HALL:    {A: ENGINE,  R: CELL,    S: KITCHEN},
        KITCHEN: {A: YARD,    R: CELL,    S: HALL},
        ENGINE:  {A: WSTAIRS, R: HALL,    S: OFFICE},
        YARD:    {A: ESTAIRS, R: KITCHEN, S: OFFICE},   # one-way chute Yard -> Office for the player
        OFFICE:  {A: WSTAIRS, R: ENGINE,  S: ESTAIRS},
        WSTAIRS: {A: WGATE,   R: ENGINE,  S: OFFICE},
        ESTAIRS: {A: EGATE,   R: YARD,    S: OFFICE},
    },
    exits=(WGATE, EGATE), start=CELL,
    g1_cycle=(WGATE, WSTAIRS, OFFICE, ESTAIRS, EGATE, ESTAIRS, OFFICE, WSTAIRS),
    g3_patrol=(ENGINE, WSTAIRS, OFFICE, ESTAIRS, YARD, OFFICE),        # ref.PATROL renamed
    g2_home=OFFICE,                                                   # ref.CHASER_HOME renamed
)

# ---------------------------------------------------------------- Map B "ladder"
L_CELL, W1, W2, WS, E1, E2, ES, L_WGATE, L_EGATE = range(9)
LADDER = Map(
    'ladder',
    ('Cell', 'West 1', 'West 2', 'West Stairs', 'East 1', 'East 2', 'East Stairs', 'West Gate', 'East Gate'),
    {
        L_CELL: {A: W1,      S: E1},
        W1:     {A: W2,      R: L_CELL, S: E1},
        W2:     {A: WS,      R: W1,     S: E2},
        WS:     {A: L_WGATE, R: W2,     S: ES},
        E1:     {A: E2,      R: L_CELL, S: W1},
        E2:     {A: ES,      R: E1,     S: W2},
        ES:     {A: L_EGATE, R: E2,     S: WS},
    },
    exits=(L_WGATE, L_EGATE), start=L_CELL,
    g1_cycle=(L_WGATE, WS, ES, L_EGATE, ES, WS),
    g3_patrol=(W1, W2, E2, E1),
    g2_home=W2,                       # CHOICE (maps): one floor below the west stairs, inside
)

MAPS = {'house': HOUSE, 'ladder': LADDER}
