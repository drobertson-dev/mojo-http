-- tests/pg/pg_check.mojo's database: HttpArena's `items` shape (its
-- async-db profile), 5,000 rows made here rather than its seed.
CREATE TABLE items (
    id INTEGER PRIMARY KEY,
    name TEXT NOT NULL,
    category TEXT NOT NULL,
    price INTEGER NOT NULL,
    quantity INTEGER NOT NULL,
    active BOOLEAN NOT NULL,
    tags JSONB NOT NULL,
    rating_score INTEGER NOT NULL,
    rating_count INTEGER NOT NULL
);
INSERT INTO items
SELECT g,
       'Item "' || g || '" — ünïcode',
       (ARRAY['home', 'books', 'toys', 'auto'])[1 + g % 4],
       1 + (g * 37) % 500,
       (g * 13) % 1000,
       g % 3 = 0,
       (CASE g % 3 WHEN 0 THEN '["new"]' WHEN 1 THEN '["eco", "fast"]' ELSE '[]' END)::jsonb,
       g % 51,
       (g * 7) % 500
FROM generate_series(1, 5000) AS g;
