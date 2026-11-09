"""Sales report of the corner shop: revenue per region, and a chart of it."""
import matplotlib.pyplot as plt
import pandas as pd


def load():
    orders = pd.read_csv("data/orders.csv")
    customers = pd.read_csv("data/customers.csv")
    return orders, customers


def flag_large_orders(orders, limit=30):
    """Mark the orders of `limit` dollars or more in a `large` column."""
    orders["large"] = False
    orders[orders["amount"] >= limit]["large"] = True
    return orders


def revenue_by_region(orders, customers):
    orders["placed_at"] = pd.to_datetime(orders["placed_at"])
    orders["amount"] = pd.to_numeric(orders["amount"], errors="coerce").fillna(0)
    paid = orders[orders["status"] != "cancelled"]
    merged = pd.merge(paid, customers, on="customer_id")
    return merged.groupby("region")["amount"].sum()


def plot_revenue(revenue):
    revenue.plot(kind="bar")
    plt.ylim(min(revenue) * 0.9, max(revenue) * 1.05)
    plt.savefig("out/revenue.png")


if __name__ == "__main__":
    orders, customers = load()
    print(revenue_by_region(orders, customers))
