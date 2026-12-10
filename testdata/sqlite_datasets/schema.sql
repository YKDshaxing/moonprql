-- Deterministic SQLite 3 test dataset for MoonPRQL vs prqlc 0.13.14 dual-execution oracle.
-- Covers NULLs, duplicates, negative values, floats, UTF-8 CJK text, ISO dates,
-- unmatched outer-join keys, and self-join hierarchies.

CREATE TABLE departments (
  id INTEGER,
  name TEXT,
  region TEXT,
  budget REAL
);

INSERT INTO departments VALUES
  (10, 'Engineering', 'CN-East', 500000.5),
  (20, 'Sales', 'US-West', 300000.0),
  (30, '研发部', '上海', 420000.25),
  (40, 'EmptyDept', NULL, 100000.0);

CREATE TABLE employees (
  id INTEGER,
  name TEXT,
  dept_id INTEGER,
  dept TEXT,
  salary INTEGER,
  bonus INTEGER,
  rating REAL,
  active INTEGER,
  hire_date TEXT,
  manager_id INTEGER
);

INSERT INTO employees VALUES
  (1, 'Alice', 10, 'eng', 120000, 15000, 4.8, 1, '2021-03-15', NULL),
  (2, 'Bob', 20, 'sales', 95000, NULL, 4.2, 1, '2022-07-01', 1),
  (3, 'Charlie', 10, 'eng', 100000, 5000, 4.5, 1, '2021-11-20', 1),
  (4, '张伟', 30, 'data', 110000, NULL, 4.9, 1, '2023-01-10', 1),
  (5, 'Eve', 10, 'eng', 80000, 2000, 3.7, 0, '2020-05-05', 3),
  (6, 'Frank', 20, 'sales', 95000, 3000, 4.2, 1, '2023-04-12', 2),
  (7, 'Grace', 99, 'ops', 85000, 0, NULL, 1, '2024-02-01', 3),
  (8, 'Heidi', 30, 'data', 110000, 10000, 4.6, 0, '2019-09-18', 4);

CREATE TABLE orders (
  id INTEGER,
  emp_id INTEGER,
  channel TEXT,
  status TEXT,
  quantity INTEGER,
  unit_price REAL,
  discount REAL,
  order_date TEXT
);

INSERT INTO orders VALUES
  (101, 1, 'web', 'paid', 2, 60.0, 10.0, '2025-01-05'),
  (102, 1, 'web', 'paid', 2, 60.0, 10.0, '2025-01-05'),
  (103, 2, 'app', 'paid', 3, 50.5, 15.0, '2025-01-06'),
  (104, 2, 'app', 'cancelled', 5, 100.0, 0.0, '2025-01-07'),
  (105, 3, 'web', 'paid', 1, 200.0, 25.5, '2025-01-08'),
  (106, 4, 'retail', 'paid', 4, 30.0, 0.0, '2025-01-09'),
  (107, 6, 'app', 'refunded', 1, 80.0, 0.0, '2025-01-10'),
  (108, 4, 'web', 'paid', 2, 75.0, NULL, '2025-01-11'),
  (109, 7, 'retail', 'paid', 1, 45.0, 5.0, '2025-01-12'),
  (110, 999, 'web', 'paid', 1, 50.0, 0.0, '2025-01-13');

CREATE TABLE events (
  id INTEGER,
  user_id INTEGER,
  event_type TEXT,
  day_num INTEGER,
  amount REAL,
  tag TEXT
);

INSERT INTO events VALUES
  (1, 1, 'view', 1, 0.0, 'home'),
  (2, 1, 'buy', 2, 50.0, 'promo'),
  (3, 1, 'buy', 3, 75.5, NULL),
  (4, 1, 'refund', 4, -20.0, 'return'),
  (5, 2, 'view', 1, 0.0, 'home'),
  (6, 2, 'buy', 2, 120.0, 'promo'),
  (7, 2, 'buy', 3, 30.0, 'vip'),
  (8, 3, 'buy', 1, 200.0, 'vip'),
  (9, 3, 'refund', 2, -50.0, 'return'),
  (10, 3, 'buy', 3, NULL, NULL);

-- Descending amounts and a trailing NULL expose accidental running frames.
CREATE TABLE audit_sales (id INTEGER PRIMARY KEY, dept TEXT, amount INTEGER);
INSERT INTO audit_sales VALUES (1, 'A', 30), (2, 'A', 20), (3, 'B', 10), (4, 'C', NULL);

-- Open-schema derive, grouping, and anonymous projection regressions.
CREATE TABLE t (id INTEGER PRIMARY KEY, x INTEGER, a TEXT);
INSERT INTO t VALUES (1, 2, 'A'), (2, 4, 'B'), (3, 6, 'A');

-- Case C from the local project proposal.
CREATE TABLE sales (id INTEGER PRIMARY KEY, dept TEXT, amount INT);
INSERT INTO sales VALUES (1, 'A', 10), (2, 'A', 10), (3, 'B', 20), (4, 'C', NULL);
