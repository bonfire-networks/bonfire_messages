defmodule Bonfire.Messages do
  @moduledoc "./README.md" |> File.stream!() |> Enum.drop(1) |> Enum.join()

  use Arrows
  use Bonfire.Common.Repo
  use Bonfire.Common.Utils
  import Untangle
  alias Bonfire.Social
  # alias Ecto.Changeset

  alias Bonfire.Data.Social.Message
  # alias Bonfire.Data.Social.PostContent
  # alias Bonfire.Data.Social.Replied

  # alias Bonfire.Me.Characters

  alias Bonfire.Social.Activities
  alias Bonfire.Social.FeedActivities
  alias Bonfire.Social.PostContents
  alias Bonfire.Social.Objects
  alias Bonfire.Social.Threads
  alias Bonfire.Social.Tags

  # alias Bonfire.Boundaries.Verbs
  import Bonfire.Boundaries.Queries
  alias Bonfire.Boundaries
  # alias Bzonfire.Boundaries.Verbs

  @behaviour Bonfire.Common.ContextModule
  def schema_module, do: Message

  # @behaviour Bonfire.Federate.ActivityPub.FederationModules
  # def federation_module,
  #   do: [{"Create", "ChatMessage"}, {"Delete", "ChatMessage"}]

  @doc """
  Save a new message as a draft (without sending it).

  ## Examples

      iex> Bonfire.Messages.draft(creator, attrs)
      {:ok, %Message{}}
  """
  def draft(context, attrs) do
    with {:ok, message} <- create(attrs, to_options(context) ++ [boundary: "message"]) do
      {:ok, message}
    end
  end

  @doc """
  Sends a message to the specified recipients.

  ## Examples

      iex> Bonfire.Messages.send(me, %{post_content: %{html_body: "test message"}}, to_user_id)
  """
  def send(sender_or_context, attrs, to \\ nil)

  def send(context, attrs, to) do
    creator = current_user_required!(context)

    # `{subject, verbs: …}` entries (eg. an incoming message's `interactionPolicy`) grant or deny single verbs, so they're kept out of the recipients, and passed on in `to_circles`, where `Acls.prepare_cast/3` takes them as such
    {verb_entries, to} =
      case to || e(attrs, :to_circles, nil) do
        tos when is_list(tos) ->
          Enum.split_with(tos, &Bonfire.Boundaries.VerbGrants.verbs_entry?/1)

        tos ->
          {[], tos}
      end

    # recipients the sender may not message (the `:message` verb) are dropped by `load_pointers`, and a send left with none fails
    to =
      to
      |> debug("tos")
      |> clean_tos()
      |> debug("clean_tos")
      |> Boundaries.load_pointers(current_user: creator, verbs: [:message])
      |> repo().maybe_preload(:character)

    # TODO: if not allowed to message, request to message?
    # |> debug("to pointers")

    cond do
      is_list(to) and to != [] and
          maybe_apply(
            Bonfire.Federate.ActivityPub.AdapterUtils,
            :service_character_among?,
            [to],
            fallback_return: false
          ) ->
        send_as_private_mention(creator, attrs, to)

      is_list(to) and to != [] ->
        send_message(context, creator, attrs, to, verb_entries)

      # nobody it is addressed to can receive it here, which a retry would not change: coded, so an incoming one ends its job as cancelled
      true ->
        {:error, Bonfire.Fail.fail(:recipient_not_found)}
    end
  end

  # A message to the instance's federation bot is for the people who can moderate the instance. A message names its recipients, so they would be named to the sender and to each other, and a reply would show them. It is a private post that mentions the bot instead, which they are given read access to (`Bonfire.Boundaries.Acls.mentions_grants/3`) without being tagged on it.
  defp send_as_private_mention(creator, attrs, to) do
    # `mentions` is read from the post's attributes (`PostContents.parse_and_prepare_contents/3`), alongside those found in the text
    attrs =
      attrs
      |> Map.drop([:to_circles, :tags])
      |> Map.put(:mentions, to)

    maybe_apply(Bonfire.Posts, :publish, [
      [current_user: creator, post_attrs: attrs, boundary: "mentions"]
    ])
  end

  defp send_message(context, creator, attrs, to, verb_entries) do
    attrs = Map.put(attrs, :tags, to)
    # |> debug("message attrs")
    opts =
      to_options(context) ++
        [
          boundary: "message",
          verbs_to_grant: Config.get([:verbs_to_grant, :message]),
          to_circles: (to || []) ++ verb_entries,
          to_feeds: [inbox: to]
        ]

    # TODO: refactor to use Epics

    with {:ok, message} <- create(attrs, opts) do
      # debug(message)
      maybe_apply(Bonfire.Social.LivePush, :emit_live_message, [
        creator,
        message,
        to
      ])

      maybe_index_message(message, context)

      Social.maybe_federate_and_gift_wrap_activity(
        creator,
        message,
        opts
      )
    end
  end

  def maybe_index_message(object, context) when is_map(object) do
    # TODO: replace with use Search Epic
    # |> debug
    # defp config(), do: Application.get_env(:bonfire_me, Users)
    if module = Extend.maybe_module(Bonfire.Posts) do
      object =
        object
        |> module.indexing_object_format()
        |> Map.put("index_type", Types.module_to_str(Message))

      maybe_apply(Bonfire.Search, :maybe_index, [object, false, context], context)
    end
  end

  # def send(creator_id, attrs, to) when is_binary(creator_id) do
  #   Bonfire.Me.Users.by_id(creator_id)
  #   ~> send(attrs, to)
  # end

  defp clean_tos(tos) when is_binary(tos), do: String.split(tos, ",") |> clean_tos()

  defp clean_tos(%{id: id}), do: id

  defp clean_tos(tos) when is_list(tos) or is_map(tos),
    do:
      tos
      |> Enum.map(fn
        {id, name} -> uid(id) || uid(name)
        other -> uid(other)
      end)
      |> filter_empty(nil)

  defp clean_tos(tos), do: tos |> filter_empty(nil)

  defp create(attrs, opts) do
    # we attempt to avoid entering the transaction as long as possible.
    changeset = changeset(:create, attrs, opts)
    repo().transact_with(fn -> repo().insert(changeset) end)
  end

  def changeset(:create, attrs, opts \\ []) do
    creator = current_user_required!(opts)

    attrs
    # |> debug("attrs")
    |> Message.changeset(%Message{}, ...)
    # optionally set a specific ID (e.g. from C2S ActivityPub pointer)
    |> then(fn cs ->
      if is_binary(attrs[:id]),
        do: Ecto.Changeset.put_change(cs, :id, attrs[:id]),
        else: cs
    end)
    # before  since we only want to tag `to` users, not mentions
    |> Tags.maybe_cast(attrs, creator, opts)
    # process text (must be done before Objects.cast). Links should be clickable, but mentions and hashtags must not be parsed: that would notify or expose the message to third parties, and create Hashtag objects out of private text
    |> PostContents.cast(
      attrs,
      creator,
      "message",
      Keyword.merge(opts, mention: false, hashtag: false)
    )
    |> maybe_spam_check(attrs, opts)
    # the files uploaded in the composer, as a post attaches them (`Bonfire.Files.Acts.AttachMedia`)
    |> maybe_attach_media(e(attrs, :uploaded_media, nil))
    |> Objects.cast_creator_caretaker(creator)
    # record replies & threads. preloads data that will be checked by `Acls`
    |> Threads.cast(attrs, creator, opts)
    # apply boundaries on all objects, note that ORDER MATTERS, as it uses data preloaded by `Threads` and `PostContents`
    |> Objects.cast_acl(creator, opts)
    |> Activities.put_assoc(:create, creator)
    # messages go in inbox feeds so we can easily count unread (TODO: switch to querying from inbox as well?)
    |> FeedActivities.put_feed_publishes(Keyword.get(opts, :to_feeds, []))

    # |> info()
  end

  defp maybe_attach_media(changeset, media) when is_list(media) and media != [] do
    maybe_apply(Bonfire.Files.Acts.AttachMedia, :cast, [changeset, media],
      fallback_return: changeset
    )
  end

  defp maybe_attach_media(changeset, _), do: changeset

  def maybe_spam_check(changeset, attrs, context),
    do:
      maybe_apply(Bonfire.Social.Acts.AntiSpam, :check!, [changeset, attrs, context],
        fallback_return: nil
      ) || changeset

  @doc """
  Attempt to read a message by its ID.

  ## Examples

      iex> Bonfire.Messages.read(message_id, current_user: me)
      %Message{}
  """
  def read(message_id, opts) when is_binary(message_id) do
    query_filter(Message, id: message_id)
    |> Activities.read(opts)
    # load audience list
    # ~> repo().maybe_preload(activity: [tags: [:character, profile: :icon]])
    ~> Objects.maybe_preload_activity_object(opts)
    |> ok()
  end

  @doc """
  Marks the messages of a conversation in the current user's inbox as read, and tells their open pages how many unread messages are left.

  ## Examples

      > Bonfire.Messages.mark_thread_seen(thread_id, current_user: me)
      2
  """
  def mark_thread_seen(thread_id, opts) do
    inbox_id = Bonfire.Social.Feeds.my_feed_id(:inbox, current_user_required!(opts))
    marked = FeedActivities.mark_thread_seen(inbox_id, thread_id, opts)

    if is_integer(marked) and marked > 0,
      do:
        Bonfire.Social.LivePush.set_counter(
          inbox_id,
          FeedActivities.unseen_count(inbox_id, opts)
        )

    marked
  end

  @doc """
  Lists messages sent by the user or sent to them, excluding replies.

  ## Options
  - `latest_in_threads` (boolean): return only the last reply in each thread (or the first message if the thread only has one)

  ## Examples

      iex> Bonfire.Messages.list(current_user)
      [%Message{}]
  """
  def list(current_user, with_user \\ nil, opts \\ [])

  def list(%{id: current_user_id} = current_user, with_user, opts)
      when is_binary(with_user) or is_list(with_user) or is_map(with_user) do
    # all messages between two people

    opts = list_options(opts)

    with_user_id = Types.uid(with_user)

    if with_user_id && with_user_id != current_user_id do
      # |> debug("list message filters")
      list_paginated(
        [
          {
            :messages_involving,
            {{with_user_id, current_user_id}, &filter/3}
          }
        ],
        current_user,
        opts
      )
    else
      list(current_user, nil, opts)
    end
  end

  def list(%{id: current_user_id} = current_user, _, opts) do
    # all current_user's message

    opts = list_options(opts)

    # replaced by the "Hide notifications and messages from" switches, which notifications share, so `dm_privacy` and the relationship tabs are no longer read
    # # Use explicit relationship filter if provided, otherwise user's DM privacy setting
    # relationship_filter =
    #   case opts[:relationship_filter] do
    #     filter when filter in [:all, :followed_only, :not_followed] ->
    #       filter
    #
    #     _ ->
    #       # Get user's DM privacy setting only when no explicit filter
    #       dm_privacy =
    #         Bonfire.Common.Settings.get([Bonfire.Messages, :dm_privacy], "everyone",
    #           current_user: current_user
    #         )
    #
    #       case to_string(dm_privacy) do
    #         "followed_only" -> :followed_only
    #         "not_followed" -> :not_followed
    #         _ -> :all
    #       end
    #   end
    #
    # base_message_filters(current_user_id, relationship_filter)
    # |> list_paginated(current_user, opts)

    [
      {:messages_involving, {current_user_id, &filter/3}},
      # what the switches leave out, or with `hidden: true` only that (the Hidden tab)
      {:hidden_audiences, {{current_user, opts[:hidden] == true}, &filter/3}}
    ]
    |> list_paginated(current_user, opts)
  end

  # unused since the audience switches replaced `dm_privacy` and the relationship tabs (see `list/3`)
  # defp base_message_filters(current_user_id, :all) do
  #   [
  #     {
  #       :messages_involving,
  #       {current_user_id, &filter/3}
  #     }
  #   ]
  # end
  #
  # defp base_message_filters(current_user_id, :followed_only) do
  #   [
  #     {
  #       :messages_involving,
  #       {current_user_id, &filter/3}
  #     },
  #     {
  #       :messages_by_relationship,
  #       {{current_user_id, :followed_only}, &filter/3}
  #     }
  #   ]
  # end
  #
  # defp base_message_filters(current_user_id, :not_followed) do
  #   [
  #     {
  #       :messages_involving,
  #       {current_user_id, &filter/3}
  #     },
  #     {
  #       :messages_by_relationship,
  #       {{current_user_id, :not_followed}, &filter/3}
  #     }
  #   ]
  # end

  def list(_current_user, _with_user, _cursor_before, _preloads), do: []

  defp list_options(opts) do
    to_options(opts)
    # TODO: only loads reply_to when displaying flat threads
    |> Keyword.put_new(
      :preload,
      if(opts[:latest_in_threads],
        do: [:posts, :with_seen],
        else: [:posts_with_reply_to, :with_seen]
      )
    )
    |> debug("opts")
  end

  defp list_paginated(
         filters,
         current_user,
         opts,
         query \\ Message
       ) do
    opts =
      to_options(opts)
      |> Keyword.put(:current_user, current_user)

    if opts[:latest_in_threads] do
      list_threads_paginated(filters, current_user, opts, query)
    else
      list_messages_paginated(filters, current_user, opts, query)
    end
  end

  defp list_messages_paginated(
         filters,
         current_user,
         opts,
         query
       ) do
    query
    # add assocs needed in timelines/feeds
    # |> proload([:activity])
    # |> debug("pre-preloads")
    |> Activities.as_permitted_for(current_user, [:see, :read])
    |> Activities.activity_preloads(opts)
    |> query_filter(filters)
    # |> debug("message_paginated_post-preloads")
    |> debug("post preloads & permissions")
    # |> tap(fn query_result -> # what's this?
    #   case query_result do
    #     %{edges: edges} when is_list(edges) ->
    #         Enum.map(edges, fn %{activity: activity} ->
    #           e(activity, :subject_id, "NO_SUBJECT_ID")
    #         end)
    #     _ ->
    #       :ok
    #   end
    # end)
    # |> repo().many() # return all items
    # return a page of items (reverse chronological) + pagination metadata
    |> repo().many_maybe_paginated(opts[:paginate], opts)

    # |> debug("result")
  end

  defp list_threads_paginated(
         filters,
         current_user,
         opts,
         query
       ) do
    # in its own subquery because a limit or cursor beside DISTINCT ON applies in thread order and before one message is picked per thread: old threads with a new reply went missing, and threads repeated on later pages
    latest_ids =
      query
      |> query_filter(filters ++ [distinct: {:threads, &Threads.filter/3}])
      |> repo().select_only_id()
      |> repo().make_subquery()

    # inner: IDs only, cursor-paginated with multiplied limit — no boundary check
    inner =
      query
      |> join(:inner, [root], latest in ^latest_ids, on: latest.id == root.id)
      |> repo().build_deferred_inner_subquery([], opts)

    # outer: join back to the small window, apply boundary check on those rows only.
    # We boundarise on deferred_join_subquery.id rather than activity.object_id because
    # for messages, message.id == activity.id == activity.object_id (same Needle pointer),
    # avoiding an extra :activity join that would break parent_as(:activity) in the EXISTS subquery.
    query
    |> join(:inner, [root], s in ^inner, on: s.id == root.id, as: :deferred_join_subquery)
    |> boundarise(deferred_join_subquery.id, current_user: current_user, verbs: [:see, :read])
    |> repo().many_paginated(opts)
    |> Activities.activity_preloads(opts)
  end

  def filter(:messages_involving, {other_user_id, current_user_id}, query)
      when is_binary(other_user_id) and is_binary(current_user_id) do
    # conversation between two specific users — must involve both
    query
    |> with_activity_and_tagged_joins()
    |> where(
      [activity: activity, tagged: tagged],
      (activity.subject_id == ^other_user_id or tagged.tag_id == ^other_user_id) and
        (activity.subject_id == ^current_user_id or tagged.tag_id == ^current_user_id)
    )
  end

  def filter(:messages_involving, current_user_id, query) when is_binary(current_user_id) do
    # inbox: messages sent by or tagged to current_user
    query
    |> with_activity_and_tagged_joins()
    |> where(
      [activity: activity, tagged: tagged],
      activity.subject_id == ^current_user_id or tagged.tag_id == ^current_user_id
    )
  end

  def filter(:messages_involving, _user_id, query), do: query

  def filter(:messages_by_relationship, {current_user_id, :followed_only}, query)
      when is_binary(current_user_id) do
    # messages from users the current user follows
    #  TODO: only select the object IDs in query instead of preloading a bunch of assocs when we just need the IDs
    # FIXME: this should filter on all thread participants, not just the sender of the last message, eg for group threads, or for messages I sent to someone
    user_ids =
      Bonfire.Social.Graph.Follows.all_objects_by_subject(current_user_id)
      |> Enum.map(&id/1)
      |> filter_empty([])

    # |> debug("FOLLOWED_USER_IDS_FOR_FILTER")

    if user_ids != [] do
      # debug("Applying followed_only filter with user IDs in WHERE clause")
      query
      |> reusable_join(:inner, [root], assoc(root, :activity), as: :activity)
      |> where([activity: activity], activity.subject_id in ^(user_ids ++ [current_user_id]))
    else
      # No followed users, return unfiltered result
      query
    end
  end

  def filter(:messages_by_relationship, {current_user_id, :not_followed}, query)
      when is_binary(current_user_id) do
    # messages from users the current user doesn't follow
    #  TODO: only select the object IDs in query instead of preloading a bunch of assocs when we just need the IDs
    # FIXME: this should filter on all thread participants, not just the sender of the last message, eg for group threads, or for messages I sent to someone
    user_ids =
      Bonfire.Social.Graph.Follows.all_objects_by_subject(current_user_id)
      |> Enum.map(&id/1)
      |> filter_empty([])

    # |> debug("user_ids for messages_by_relationship :not_followed")

    if user_ids != [] do
      query
      |> reusable_join(:inner, [root], assoc(root, :activity), as: :activity)
      |> where([activity: activity], activity.subject_id not in ^(user_ids ++ [current_user_id]))
    else
      # return unfiltered result
      query
    end
  end

  def filter(:messages_by_relationship, {_user_id, _filter_type}, query) do
    # fallback for unknown filter types
    query
  end

  # the reader's hidden audiences, as the same conditions the notifications feed and delivery hide by, judged per message by its sender. What the reader sent is never from an audience they hide
  def filter(:hidden_audiences, {current_user, hidden?}, query) do
    case Bonfire.Social.Notifications.hidden_audiences(current_user: current_user) do
      [] ->
        if hidden?, do: where(query, false), else: query

      keys ->
        from_hidden =
          Enum.reduce(keys, dynamic(false), fn key, any ->
            dynamic(
              ^any or
                ^Bonfire.Social.Notifications.audience_condition(key, current_user: current_user)
            )
          end)

        me = id(current_user)

        # one dynamic, since Ecto only takes one at the top level of a `where`
        condition =
          if hidden?,
            do: dynamic([activity: activity], activity.subject_id != ^me and ^from_hidden),
            else: dynamic([activity: activity], activity.subject_id == ^me or not (^from_hidden))

        query
        |> with_activity_and_tagged_joins()
        |> where(^condition)
    end
  end

  defp with_activity_and_tagged_joins(query) do
    query
    |> reusable_join(:left, [root], assoc(root, :activity), as: :activity)
    |> reusable_join(:left, [activity: activity], assoc(activity, :tagged), as: :tagged)
  end

  @doc """
  Publishes an activity to the ActivityPub.

  ## Examples

      iex> Bonfire.Messages.ap_publish_activity(subject, verb, message)
  """
  def ap_publish_activity(subject, verb, message) do
    message =
      message
      |> repo().maybe_preload([
        :post_content,
        # with the cover flag of each media (`Bonfire.Files.media_preloader/0`), for the outgoing `image`
        {:media, maybe_apply(Bonfire.Files, :media_preloader, [], fallback_return: [])},
        :created,
        :sensitive,
        # recipients
        :tags,
        replied: [
          # thread: [:created], reply_to: [:created]
        ]
      ])
      # |> Activities.object_preload_create_activity()
      |> debug("message to federate")

    %{actor: actor, context: context, to: to, reply_to: reply_to, recipients: recipients} =
      ap_publish_prepare_metadata(subject, verb, message)

    # object = %{
    #   # "ChatMessage", # TODO: use ChatMessage with peers that support it?
    #   "type" => "Note",
    #   "actor" => actor.ap_id,
    #   "name" => e(message, :post_content, :name, nil),
    #   "summary" => e(message, :post_content, :summary, nil),
    #   "content" => Text.maybe_markdown_to_html(e(message, :post_content, :html_body, nil)),
    #   "to" => to,
    #   "context" => context,
    #   "inReplyTo" => reply_to,
    #   "tag" =>
    #     Enum.map(recipients, fn actor ->
    #       %{
    #         "href" => actor.ap_id,
    #         "name" => actor.username,
    #         "type" => "Mention"
    #       }
    #     end)
    # }

    object =
      PostContents.ap_prepare_object_note(
        subject,
        verb,
        message,
        actor,
        recipients,
        context,
        reply_to
      )
      |> then(fn object ->
        if files = Extend.maybe_module(Bonfire.Files),
          do: files.ap_merge_media(object, e(message, :media, nil)),
          else: object
      end)
      |> Map.put("to", to)

    params = %{
      actor: actor,
      context: context,
      object: object,
      to: to,
      pointer: uid(message)
    }

    if verb == :edit, do: ActivityPub.update(params), else: ActivityPub.create(params)
  end

  def ap_publish_prepare_metadata(subject, _verb, message) do
    # TODO: extensible
    recipient_types = [Bonfire.Data.Identity.User.__pointers__(:table_id)]

    recipients =
      Enum.filter(e(message, :tags, []), fn tag ->
        # FIXME: this means that any tagged user will receive the message, which may be a problem if the UI allows @ mentioning or otherwise tagging users for messages without the intention of sending them a message
        tag.table_id in recipient_types
      end)
      |> ActivityPub.Actor.list_cached()

    to = Enum.map(recipients, fn %{ap_id: ap_id} -> ap_id end)

    context = e(message, :replied, :thread, nil) || e(message, :replied, :thread_id, nil)
    context = if context, do: Threads.ap_prepare(context)

    reply_to = e(message, :replied, :reply_to, nil) || e(message, :replied, :reply_to_id, nil)
    reply_to = if reply_to, do: Threads.ap_prepare(reply_to)

    {:ok, actor} = ActivityPub.Actor.get_cached(pointer: subject)

    %{actor: actor, context: context, to: to, reply_to: reply_to, recipients: recipients}
  end

  # @doc """
  # Receives an activity from ActivityPub.

  # ## Examples

  #     iex> Bonfire.Messages.ap_receive_activity(creator, activity, object)
  # """
  # def ap_receive_activity(creator, activity, object) do
  #   with {:ok, messaged} <- Bonfire.Me.Users.by_ap_id(hd(activity.data["to"])) do
  #     # TODO: refactor to use Bonfire.Social.PostContents.ap_receive_attrs_prepare
  #     attrs = %{
  #       to_circles: [messaged.id],
  #       post_content: %{html_body: object.data["content"]}
  #     }

  #     Bonfire.Messages.send(creator, attrs)
  #   end
  # end
end
