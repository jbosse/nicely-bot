defmodule NicelyBot.Tenor do
  @search_url "https://g.tenor.com/v1/search"

  def find_gif_url(search_term) do
    search_term
    |> query_url()
    |> get!()
    |> parse_body()
    |> pick_random_result()
    |> pick_random_media()
    |> get_gif_url()
  end

  defp query_url(query) do
    params = [key: Application.fetch_env!(:nicely_bot, :tenor_api_key), limit: 10, q: query]
    "#{@search_url}?#{URI.encode_query(params)}"
  end

  defp get!(url) do
    :get |> Finch.build(url) |> Finch.request!(NicelyBot.Finch)
  end

  defp parse_body(%Finch.Response{status: 200, body: body}), do: body |> Jason.decode()

  defp pick_random_result({:ok, %{"results" => results}}), do: results |> Enum.random()

  defp pick_random_media(%{"media" => media}), do: media |> Enum.random()

  defp get_gif_url(%{"gif" => %{"url" => url}}), do: url
end
