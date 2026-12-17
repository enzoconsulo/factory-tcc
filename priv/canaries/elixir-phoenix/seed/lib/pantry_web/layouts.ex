defmodule PantryWeb.Layouts do
  use Phoenix.Component

  def root(assigns) do
    ~H"""
    <!DOCTYPE html>
    <html lang="en">
      <head><meta charset="utf-8" /><title>Pantry</title></head>
      <body>{@inner_content}</body>
    </html>
    """
  end
end
