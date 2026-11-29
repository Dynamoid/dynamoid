# frozen_string_literal: true

require 'bigdecimal'
require 'securerandom'
require 'yaml'

require 'dynamoid/persistence/import'
require 'dynamoid/persistence/update_fields'
require 'dynamoid/persistence/upsert'
require 'dynamoid/persistence/save'
require 'dynamoid/persistence/inc'
require 'dynamoid/persistence/update_validations'
require 'dynamoid/persistence/item_updater_with_dumping'

module Dynamoid
  # Persistence is responsible for dumping objects to and marshalling objects from the data store. It tries to reserialize
  # values to be of the same type as when they were passed in, based on the fields in the class.
  module Persistence
    extend ActiveSupport::Concern

    attr_accessor :new_record, :destroyed
    alias new_record? new_record
    alias destroyed? destroyed

    # @private
    UNIX_EPOCH_DATE = Date.new(1970, 1, 1).freeze

    module ClassMethods
      def table_name
        return @table_name if @table_name

        if options[:arn]
          @table_name = options[:arn]
          return @table_name
        end

        base_name = options[:name] || base_class.name.split('::').last.downcase.pluralize
        namespace = Dynamoid::Config.namespace.to_s
        @table_name = [namespace, base_name].reject(&:empty?).join('_')
      end

      # Create a table.
      #
      # Uses a configuration specified in a model class (with the +table+
      # method) e.g. table name, schema (hash and range keys), global and local
      # secondary indexes, billing mode and write/read capacity.
      #
      # For instance here
      #
      # ```
      # class User
      #   include Dynamoid::Document
      #
      #   table key: :uuid
      #   range :last_name
      #
      #   field :first_name
      #   field :last_name
      # end
      #
      # User.create_table
      # ```
      #
      # +create_table+ method call will create a table +dynamoid_users+ with
      # hash key +uuid+ and range key +name+, DynamoDB default billing mode and
      # Dynamoid default read/write capacity units (100/20).
      #
      # All the configuration can be overridden with +options+ argument.
      #
      #   User.create_table(table_name: 'users', read_capacity: 200, write_capacity: 40)
      #
      # Dynamoid creates a table asynchronously by default, returning +self+
      # immediately without waiting for the table to become available.
      #
      # To wait until a table is created and available, pass +sync: true+:
      #
      #   User.create_table(sync: true)
      #
      # When +sync: true+ is specified, Dynamoid polls the table status until it
      # becomes available. Tables with Global Secondary Indexes (GSIs) always
      # poll synchronously; tables with Local Secondary Indexes (LSIs) default to
      # +sync: true+ unless +sync: false+ is passed explicitly.
      #
      # Polling is configured with +Dynamoid::Config.sync_retry_max_times+ and
      # +Dynamoid::Config.sync_retry_wait_seconds+ configuration options. If the
      # retry limit is reached while the table is still creating, Dynamoid stops
      # polling and returns without raising an exception.
      #
      # Subsequent method calls for the same table will be ignored.
      #
      # @param options [Hash]
      #
      # @option options [Symbol] :table_name name of the table
      # @option options [Symbol] :id hash key name of the table
      # @option options [Symbol] :hash_key_type Dynamoid type of the hash key - +:string+, +:integer+ or any other scalar type
      # @option options [Hash] :range_key a Hash with range key name and type in format +{ <name> => <type> }+ e.g. +{ last_name: :string }+
      # @option options [String] :billing_mode billing mode of a table - either +PROVISIONED+ (default) or +PAY_PER_REQUEST+ (for On-Demand Mode)
      # @option options [Integer] :read_capacity read capacity units for the table; does not work on existing tables and is ignored when billing mode is +PAY_PER_REQUEST+
      # @option options [Integer] :write_capacity write capacity units for the table; does not work on existing tables and is ignored when billing mode is +PAY_PER_REQUEST+
      # @option options [Hash] :local_secondary_indexes
      # @option options [Hash] :global_secondary_indexes
      # @option options [true|false] :sync specifies should the method call be synchronous and wait until a table is completely created
      #
      # @raise [Dynamoid::Errors::UnsupportedKeyType] if the partition key or sort key field uses a non-scalar type not supported by DynamoDB keys
      # @return [Class] self
      # @since 0.4.0
      def create_table(options = {})
        range_key_hash = if range_key
                           { range_key => PrimaryKeyTypeMapping.dynamodb_type(attributes[range_key][:type], attributes[range_key]) }
                         end

        options = {
          id: hash_key,
          table_name: table_name,
          billing_mode: capacity_mode,
          write_capacity: write_capacity,
          read_capacity: read_capacity,
          range_key: range_key_hash,
          hash_key_type: PrimaryKeyTypeMapping.dynamodb_type(attributes[hash_key][:type], attributes[hash_key]),
          local_secondary_indexes: local_secondary_indexes.values,
          global_secondary_indexes: global_secondary_indexes.values
        }.merge(options)

        created_successfuly = Dynamoid.adapter.create_table(options[:table_name], options[:id], options)

        if created_successfuly && self.options[:expires]
          attribute = self.options[:expires][:field]
          Dynamoid.adapter.update_time_to_live(options[:table_name], attribute)
        end

        self
      end

      # Deletes the table for the model.
      #
      # Dynamoid deletes a table asynchronously and doesn't wait until a table
      # is deleted completely.
      #
      # Subsequent method calls for the same table will be ignored.
      # @return [Model class] self
      def delete_table
        Dynamoid.adapter.delete_table(table_name)
        self
      end

      # @private
      def from_database(attrs = {})
        klass = choose_right_class(attrs)
        attrs_undumped = Undumping.undump_attributes(attrs, klass.attributes)
        klass.new(attrs_undumped).tap { |r| r.new_record = false }
      end

      # Create several models at once.
      #
      #   users = User.import([{ name: 'a' }, { name: 'b' }])
      #
      # +import+ is a relatively low-level method and bypasses some
      # mechanisms like callbacks and validation.
      #
      # It sets timestamp fields +created_at+ and +updated_at+ if they are
      # blank. It sets a hash key field as well if it's blank. It expects that
      # the hash key field is +string+ and sets a random UUID value if the field
      # value is blank. All the field values are type casted to the declared
      # types.
      #
      # It works efficiently and uses the `BatchWriteItem` operation. In order
      # to cope with throttling it uses a backoff strategy if it's specified with
      # `Dynamoid::Config.backoff` configuration option.
      #
      # Because of the nature of DynamoDB and its limits only 25 models can be
      # saved at once. So multiple HTTP requests can be sent to DynamoDB.
      #
      # @param array_of_attributes [Array<Hash>]
      # @return [Array] Created models
      def import(array_of_attributes)
        Import.call(self, array_of_attributes)
      end

      # Create a model.
      #
      # Initializes a new model and immediately saves it into DynamoDB.
      #
      #   User.create(first_name: 'Mark', last_name: 'Tyler')
      #
      # Accepts both Hash and Array of Hashes and can create several models.
      #
      #   User.create([{ first_name: 'Alice' }, { first_name: 'Bob' }])
      #
      # Instantiates a model and pass it into an optional block to set other
      # attributes.
      #
      # ```
      # User.create(first_name: 'Mark') do |u|
      #   u.age = 21
      # end
      # ```
      #
      # Validates model and runs callbacks.
      #
      # Raises +Dynamoid::Errors::MissingRangeKey+ if a sort key is required
      # but not specified or has value +nil+.
      #
      # @param attrs [Hash|Array<Hash>] Attributes of a model
      # @param block [Proc] Block to process a document after initialization
      # @return [Dynamoid::Document] The created document
      # @since 0.2.0
      def create(attrs = {}, &block)
        if attrs.is_a?(Array)
          attrs.map { |attr| create(attr, &block) }
        else
          build(attrs, &block).tap(&:save)
        end
      end

      # Create a model.
      #
      # Initializes a new object and immediately saves it into DynamoDB.
      #
      #   User.create!(first_name: 'Mark', last_name: 'Tyler')
      #
      # Raises an exception +Dynamoid::Errors::DocumentNotValid+ if validation
      # failed.
      #
      # If any of the +before_*+ callbacks throws +:abort+ the creation is
      # cancelled and +create!+ raises +Dynamoid::Errors::RecordNotSaved+.
      #
      # Accepts both Hash and Array of Hashes and can create several
      # models.
      #
      #   User.create!([{ first_name: 'Alice' }, { first_name: 'Bob' }])
      #
      # Instantiates a model and pass it into an optional block to set other
      # attributes.
      #
      # ```
      # User.create!(first_name: 'Mark') do |u|
      #   u.age = 21
      # end
      # ```
      #
      # Validates model and runs callbacks.
      #
      # Raises +Dynamoid::Errors::MissingRangeKey+ if a sort key is required
      # but not specified or has value +nil+.
      #
      # @param attrs [Hash|Array<Hash>] Attributes with which to create the object.
      # @param block [Proc] Block to process a document after initialization
      # @return [Dynamoid::Document] The created document
      # @since 0.2.0
      def create!(attrs = {}, &block)
        if attrs.is_a?(Array)
          attrs.map { |attr| create!(attr, &block) }
        else
          build(attrs, &block).tap(&:save!)
        end
      end

      # Update document with provided attributes.
      #
      # Instantiates document and saves changes. Runs validations and
      # callbacks. Don't save changes if validation fails.
      #
      #   User.update('1', age: 26)
      #
      # If range key is declared for a model it should be passed as well:
      #
      #   User.update('1', 'Tylor', age: 26)
      #
      # @param hash_key [Scalar value] hash key
      # @param range_key_value [Scalar value] range key (optional)
      # @param attrs [Hash]
      # @return [Dynamoid::Document] Updated document
      def update(hash_key, range_key_value = nil, attrs)
        model = find(hash_key, range_key: range_key_value, consistent_read: true)
        model.update_attributes(attrs)
        model
      end

      # Update document with provided attributes.
      #
      # Instantiates document and saves changes. Runs validations and
      # callbacks.
      #
      #   User.update!('1', age: 26)
      #
      # If range key is declared for a model it should be passed as well:
      #
      #   User.update('1', 'Tylor', age: 26)
      #
      # Raises +Dynamoid::Errors::DocumentNotValid+ exception if validation fails.
      #
      # @param hash_key [Scalar value] hash key
      # @param range_key_value [Scalar value] range key (optional)
      # @param attrs [Hash]
      # @return [Dynamoid::Document] Updated document
      def update!(hash_key, range_key_value = nil, attrs)
        model = find(hash_key, range_key: range_key_value, consistent_read: true)
        model.update_attributes!(attrs)
        model
      end

      # Update document.
      #
      # Doesn't run validations and callbacks.
      #
      #   User.update_fields('1', age: 26)
      #
      # If range key is declared for a model it should be passed as well:
      #
      #   User.update_fields('1', 'Tylor', age: 26)
      #
      # Can make a conditional update so a document will be updated only if it
      # meets the specified conditions. Conditions can be specified as a +Hash+
      # with +:if+ key:
      #
      #   User.update_fields('1', { age: 26 }, { if: { version: 1 } })
      #
      # Here +User+ model has an integer +version+ field and the document will
      # be updated only if the +version+ attribute currently has value 1.
      #
      # If a document with specified hash and range keys doesn't exist or
      # conditions were specified and failed the method call returns +nil+.
      #
      # To check if some attribute (or attributes) isn't stored in a DynamoDB
      # item (e.g. it wasn't set explicitly) there is another condition -
      # +unless_exists+:
      #
      #   user = User.create(name: 'Tylor')
      #   User.update_fields(user.id, { age: 18 }, { unless_exists: [:age] })
      #
      # +update_fields+ uses the +UpdateItem+ operation so it saves changes and
      # loads an updated document back with one HTTP request.
      #
      # Raises a +Dynamoid::Errors::UnknownAttribute+ exception if any of the
      # attributes is not on the model
      #
      # Raises +Dynamoid::Errors::MissingHashKey+ if a partition key has value
      # +nil+ and +Dynamoid::Errors::MissingRangeKey+ if a sort key is required
      # but has value +nil+.
      #
      # @param hash_key_value [Scalar value] hash key
      # @param range_key_value [Scalar value] range key (optional)
      # @param attrs [Hash]
      # @param conditions [Hash] (optional)
      # @option conditions [Hash] :if conditions on attribute values
      # @option conditions [Hash] :unless_exists conditions on attributes presence
      # @return [Dynamoid::Document|nil] Updated document
      def update_fields(hash_key_value, range_key_value = nil, attrs = {}, conditions = {})
        optional_params = [range_key_value, attrs, conditions].compact
        if optional_params.first.is_a?(Hash)
          range_key_value = nil
          attrs, conditions = optional_params[0..1]
        else
          range_key_value = optional_params.first
          attrs, conditions = optional_params[1..2]
        end

        UpdateFields.call(self,
                          partition_key: hash_key_value,
                          sort_key: range_key_value,
                          attributes: attrs,
                          conditions: conditions)
      end

      # Update an existing document or create a new one.
      #
      # If a document with specified hash and range keys doesn't exist it
      # creates a new document with specified attributes. Doesn't run
      # validations and callbacks.
      #
      #   User.upsert('1', age: 26)
      #
      # If range key is declared for a model it should be passed as well:
      #
      #   User.upsert('1', 'Tylor', age: 26)
      #
      # Can make a conditional update so a document will be updated only if it
      # meets the specified conditions. Conditions can be specified as a +Hash+
      # with +:if+ key:
      #
      #   User.upsert('1', { age: 26 }, { if: { version: 1 } })
      #
      # Here +User+ model has an integer +version+ field and the document will
      # be updated only if the +version+ attribute currently has value 1.
      #
      # To check if some attribute (or attributes) isn't stored in a DynamoDB
      # item (e.g. it wasn't set explicitly) there is another condition -
      # +unless_exists+:
      #
      #   user = User.create(name: 'Tylor')
      #   User.upsert(user.id, { age: 18 }, { unless_exists: [:age] })
      #
      # If conditions were specified and failed the method call returns +nil+.
      #
      # +upsert+ uses the +UpdateItem+ operation so it saves changes and loads
      # an updated document back with one HTTP request.
      #
      # Raises a +Dynamoid::Errors::UnknownAttribute+ exception if any of the
      # attributes is not declared in the model class.
      #
      # Raises +Dynamoid::Errors::MissingHashKey+ if a partition key has value
      # +nil+ and raises +Dynamoid::Errors::MissingRangeKey+ if a sort key is
      # required but has value +nil+.
      #
      # @param hash_key_value [Scalar value] hash key
      # @param range_key_value [Scalar value] range key (optional)
      # @param attrs [Hash]
      # @param conditions [Hash] (optional)
      # @option conditions [Hash] :if conditions on attribute values
      # @option conditions [Hash] :unless_exists conditions on attributes presence
      # @return [Dynamoid::Document|nil] Updated document
      def upsert(hash_key_value, range_key_value = nil, attrs = {}, conditions = {})
        optional_params = [range_key_value, attrs, conditions].compact
        if optional_params.first.is_a?(Hash)
          range_key_value = nil
          attrs, conditions = optional_params[0..1]
        else
          range_key_value = optional_params.first
          attrs, conditions = optional_params[1..2]
        end

        Upsert.call(self,
                    partition_key: hash_key_value,
                    sort_key: range_key_value,
                    attributes: attrs,
                    conditions: conditions)
      end

      # Increase a numeric field by specified value.
      #
      #   User.inc('1', age: 2)
      #
      # Can update several fields at once.
      #
      #   User.inc('1', age: 2, version: 1)
      #
      # If range key is declared for a model it should be passed as well:
      #
      #   User.inc('1', 'Tylor', age: 2)
      #
      # It's an atomic operation it does not interfere with other write
      # requests.
      #
      # Uses efficient low-level +UpdateItem+ operation and does only one HTTP
      # request.
      #
      # Doesn't run validations and callbacks. Doesn't update +created_at+ and
      # +updated_at+ as well.
      #
      # When `:touch` option is passed the timestamp columns are updating. If
      # attribute names are passed, they are updated along with updated_at
      # attribute:
      #
      #   User.inc('1', age: 2, touch: true)
      #   User.inc('1', age: 2, touch: :viewed_at)
      #   User.inc('1', age: 2, touch: [:viewed_at, :accessed_at])
      #
      # Raises +Dynamoid::Errors::MissingHashKey+ if a partition key has value
      # +nil+ and raises +Dynamoid::Errors::MissingRangeKey+ if a sort key is
      # required but has value +nil+ or is missing.
      #
      # @param hash_key_value [Scalar value] hash key
      # @param range_key_value [Scalar value] range key (optional)
      # @param counters [Hash] value to increase by
      # @option counters [true | Symbol | Array<Symbol>] :touch to update update_at attribute and optionally the specified ones
      # @return [Model class] self
      def inc(hash_key_value, range_key_value = nil, counters)
        # It's similar to Rails' #update_counters.
        Inc.call(self, hash_key_value, range_key_value, **counters)
        self
      end

      # Delete a model by a given primary key.
      #
      # Raises +Dynamoid::Errors::MissingHashKey+ if a partition key has value
      # +nil+ and raises +Dynamoid::Errors::MissingRangeKey+ if a sort key is
      # required but has value +nil+ or is missing.
      #
      # @param ids [String|Array] primary key or an array of primary keys
      # @return nil
      #
      # @example Delete a model by given partition key:
      #   User.delete(user_id)
      #
      # @example Delete a model by given partition and sort keys:
      #   User.delete(user_id, sort_key)
      #
      # @example Delete multiple models by given partition keys:
      #   User.delete([id1, id2, id3])
      #
      # @example Delete multiple models by given partition and sort keys:
      #   User.delete([[id1, sk1], [id2, sk2], [id3, sk3]])
      def delete(*ids)
        if ids.empty?
          raise Dynamoid::Errors::MissingHashKey
        end

        if ids[0].is_a?(Array)
          # given multiple keys
          #   Model.delete([id1, id2, id3])
          keys = ids[0] # ignore other arguments

          ids = []
          if self.range_key
            # compound primary key
            # expect [hash key, range key] pairs

            range_key = []

            # assume all elements are pairs, that's arrays
            keys.each do |pk, sk|
              raise Dynamoid::Errors::MissingHashKey if pk.nil?
              raise Dynamoid::Errors::MissingRangeKey if self.range_key && sk.nil?

              partition_key_dumped = cast_and_dump(hash_key, pk)
              sort_key_dumped = cast_and_dump(self.range_key, sk)

              ids << partition_key_dumped
              range_key << sort_key_dumped
            end
          else
            # simple primary key

            range_key = nil

            keys.each do |pk|
              raise Dynamoid::Errors::MissingHashKey if pk.nil?

              partition_key_dumped = cast_and_dump(hash_key, pk)
              ids << partition_key_dumped
            end
          end

          options = range_key ? { range_key: range_key } : {}
          Dynamoid.adapter.delete(table_name, ids, options)
        else
          # given single primary key:
          #   Model.delete(partition_key)
          #   Model.delete(partition_key, sort_key)

          partition_key, sort_key = ids

          raise Dynamoid::Errors::MissingHashKey if partition_key.nil?
          raise Dynamoid::Errors::MissingRangeKey if range_key? && sort_key.nil?

          options = sort_key ? { range_key: cast_and_dump(self.range_key, sort_key) } : {}
          partition_key_dumped = cast_and_dump(hash_key, partition_key)

          Dynamoid.adapter.delete(table_name, partition_key_dumped, options)
        end

        nil
      end

      # Execute a modifying PartiQL statement (+INSERT+, +UPDATE+, or +DELETE+).
      #
      # Executes the given PartiQL statement directly against DynamoDB and
      # returns +nil+.
      #
      # Modifications bypass Dynamoid's model lifecycle: validations, callbacks,
      # dirty tracking, automatic timestamps, and optimistic locking are
      # skipped. Table names in the statement must match the underlying DynamoDB
      # table name (such as +User.table_name+). Bind parameter values are passed
      # directly to DynamoDB without type casting or conversion to DynamoDB's
      # underlying storage format (for example, +:datetime+ and +:date+ values
      # must be passed in their stored representation, such as numeric Unix
      # epoch timestamps or ISO 8601 strings).
      #
      # @param statement [String] PartiQL statement
      # @param parameters [Array] a list of bind parameters (optional)
      # @return nil
      #
      # @example Insert an item
      #   User.execute_partiql(
      #     "INSERT INTO \"#{User.table_name}\" VALUE { 'id': ?, 'name': ?, 'age': ? }",
      #     ['101', 'Alice', 28]
      #   )
      #
      # @example Update an item
      #   User.execute_partiql(
      #     "UPDATE \"#{User.table_name}\" SET age = ? WHERE id = ?",
      #     [29, '101']
      #   )
      #
      # @example Delete an item
      #   User.execute_partiql(
      #     "DELETE FROM \"#{User.table_name}\" WHERE id = ?",
      #     ['101']
      #   )
      def execute_partiql(statement, parameters = [])
        Dynamoid.adapter.execute(statement, parameters)
        nil
      end
    end

    # Update document timestamps.
    #
    # Set +updated_at+ attribute to current DateTime.
    #
    #   post.touch
    #
    # Can update other fields in addition with the same timestamp if their
    # names passed as arguments.
    #
    #   user.touch(:last_login_at, :viewed_at)
    #
    # Some specific value can be used to save:
    #
    #   user.touch(time: 1.hour.ago)
    #
    # No validation is performed and only +after_touch+ callback is called.
    #
    # The method must be used on a persisted object, otherwise
    # +Dynamoid::Errors::Error+ will be thrown.
    #
    # @param names [*Symbol] a list of attribute names to update (optional)
    # @param time [Time] datetime value that can be used instead of the current time (optional)
    # @return [Dynamoid::Document] self
    def touch(*names, time: nil)
      if new_record?
        raise Dynamoid::Errors::Error, 'cannot touch on a new or destroyed record object'
      end

      time_to_assign = time || DateTime.now

      self.updated_at = time_to_assign
      names.each do |name|
        attributes[name] = time_to_assign
      end

      attribute_names = names.map(&:to_sym) + [:updated_at]
      attributes_with_values = attributes.slice(*attribute_names)

      run_callbacks :touch do
        self.class.update_fields(hash_key, range_value, attributes_with_values)
        clear_attribute_changes(attribute_names.map(&:to_s))
      end

      self
    end

    # Is this object persisted in DynamoDB?
    #
    #   user = User.new
    #   user.persisted? # => false
    #
    #   user.save
    #   user.persisted? # => true
    #
    # @return [true|false]
    # @since 0.2.0
    def persisted?
      !(new_record? || @destroyed)
    end

    # Create new model or persist changes.
    #
    # Run the validation and callbacks. Returns +true+ if saving is successful
    # and +false+ otherwise.
    #
    #   user = User.new
    #   user.save # => true
    #
    #   user.age = 26
    #   user.save # => true
    #
    # Validation can be skipped with +validate: false+ option:
    #
    #   user = User.new(age: -1)
    #   user.save(validate: false) # => true
    #
    # +save+ by default sets timestamps attributes - +created_at+ and
    # +updated_at+ when creates new model and updates +updated_at+ attribute
    # when updates already existing one.
    #
    # Changing +updated_at+ attribute at updating a model can be skipped with
    # +touch: false+ option:
    #
    #   user.save(touch: false)
    #
    # If a model is new and hash key (+id+ by default) is not assigned yet
    # it was assigned implicitly with random UUID value.
    #
    # If +lock_version+ attribute is declared it will be incremented. If it's
    # blank then it will be initialized with 1.
    #
    # +save+ method call raises +Dynamoid::Errors::RecordNotUnique+ exception
    # if primary key (hash key + optional range key) already exists in a
    # table.
    #
    # +save+ method call raises +Dynamoid::Errors::StaleObjectError+ exception
    # if there is +lock_version+ attribute and the document in a table was
    # already changed concurrently and +lock_version+ was consequently
    # increased.
    #
    # Raises +Dynamoid::Errors::MissingHashKey+ if a model is already persisted
    # and a partition key has value +nil+ and raises
    # +Dynamoid::Errors::MissingRangeKey+ if a sort key is required but has
    # value +nil+.
    #
    # When a table is not created yet the first +save+ method call will create
    # a table. It's useful in test environment to avoid explicit table
    # creation.
    #
    # @param options [Hash] (optional)
    # @option options [true|false] :validate validate a model or not - +true+ by default (optional)
    # @option options [true|false] :touch update tiemstamps fields or not - +true+ by default (optional)
    # @return [true|false] Whether saving successful or not
    # @since 0.2.0
    def save(options = {})
      if Dynamoid.config.create_table_on_save
        self.class.create_table(sync: true)
      end

      create_or_update = new_record? ? :create : :update

      run_callbacks(:save) do
        run_callbacks(create_or_update) do
          Save.call(self, touch: options[:touch])
        end
      end
    end

    # Create new model or persist changes.
    #
    # Run the validation and callbacks. Raises
    # +Dynamoid::Errors::DocumentNotValid+ is validation fails.
    #
    #   user = User.create
    #
    #   user.age = 26
    #   user.save! # => user
    #
    # Validation can be skipped with +validate: false+ option:
    #
    #   user = User.new(age: -1)
    #   user.save!(validate: false) # => user
    #
    # If any of the +before_*+ callbacks throws +:abort+ the saving is
    # cancelled and +save!+ raises +Dynamoid::Errors::RecordNotSaved+.
    #
    # +save!+ by default sets timestamps attributes - +created_at+ and
    # +updated_at+ when creates new model and updates +updated_at+ attribute
    # when updates already existing one.
    #
    # Changing +updated_at+ attribute at updating a model can be skipped with
    # +touch: false+ option:
    #
    #   user.save!(touch: false)
    #
    # If a model is new and hash key (+id+ by default) is not assigned yet
    # it was assigned implicitly with random UUID value.
    #
    # If +lock_version+ attribute is declared it will be incremented. If it's
    # blank then it will be initialized with 1.
    #
    # +save!+ method call raises +Dynamoid::Errors::RecordNotUnique+ exception
    # if primary key (hash key + optional range key) already exists in a
    # table.
    #
    # +save!+ method call raises +Dynamoid::Errors::StaleObjectError+ exception
    # if there is +lock_version+ attribute and the document in a table was
    # already changed concurrently and +lock_version+ was consequently
    # increased.
    #
    # +save!+ method call raises +Dynamoid::Errors::RecordNotSaved+ exception
    # if some callback aborted execution.
    #
    # Raises +Dynamoid::Errors::MissingHashKey+ if a model is already persisted
    # and a partition key has value +nil+ and raises
    # +Dynamoid::Errors::MissingRangeKey+ if a sort key is required but has
    # value +nil+.
    #
    # When a table is not created yet the first +save!+ method call will create
    # a table. It's useful in test environment to avoid explicit table
    # creation.
    #
    # @param options [Hash] (optional)
    # @option options [true|false] :validate validate a model or not - +true+ by default (optional)
    # @option options [true|false] :touch update tiemstamps fields or not - +true+ by default (optional)
    # @return [true|false] Whether saving successful or not
    def save!(options = {})
      # validation is handled in the Validation module

      if Dynamoid.config.create_table_on_save
        self.class.create_table(sync: true)
      end

      create_or_update = new_record? ? :create : :update
      aborted = true

      run_callbacks(:save) do
        run_callbacks(create_or_update) do
          aborted = false
          Save.call(self, touch: options[:touch])
        end
      end

      if aborted
        raise Dynamoid::Errors::RecordNotSaved, self
      end

      self
    end

    # Update multiple attributes at once, saving the object once the updates
    # are complete.
    #
    # Returns +true+ if saving is successful and +false+
    # otherwise.
    #
    #   user.update_attributes(age: 27, last_name: 'Tylor')
    #
    # Raises a +Dynamoid::Errors::UnknownAttribute+ exception if any of the
    # attributes is not on the model
    #
    # Raises +Dynamoid::Errors::MissingHashKey+ if a partition key has value
    # +nil+ and raises +Dynamoid::Errors::MissingRangeKey+ if a sort key is
    # required but has value +nil+.
    #
    # @param attributes [Hash] a hash of attributes to update
    # @return [true|false] Whether updating successful or not
    # @since 0.2.0
    def update_attributes(attributes)
      attributes.each { |attribute, value| write_attribute(attribute, value) }
      save
    end

    # Update multiple attributes at once, saving the object once the updates
    # are complete.
    #
    #   user.update_attributes!(age: 27, last_name: 'Tylor')
    #
    # Raises a +Dynamoid::Errors::DocumentNotValid+ exception if some vaidation
    # fails.
    #
    # If any of the +before_*+ callbacks throws +:abort+ the updating is
    # cancelled and +update_attributes!+ raises
    # +Dynamoid::Errors::RecordNotSaved+.
    #
    # Raises a +Dynamoid::Errors::UnknownAttribute+ exception if any of the
    # attributes is not on the model
    #
    # Raises +Dynamoid::Errors::MissingHashKey+ if a partition key has value
    # +nil+ and raises +Dynamoid::Errors::MissingRangeKey+ if a sort key is
    # required but has value +nil+.
    #
    # @param attributes [Hash] a hash of attributes to update
    def update_attributes!(attributes)
      attributes.each { |attribute, value| write_attribute(attribute, value) }
      save!
    end

    # Update a single attribute, saving the object afterwards.
    #
    #   user.update_attribute(:last_name, 'Tylor')
    #
    # Validation is skipped.
    #
    # Raises a +Dynamoid::Errors::UnknownAttribute+ exception if any of the
    # attributes is not on the model
    #
    # @param attribute [Symbol] attribute name to update
    # @param value [Object] the value to assign it
    # @return [Dynamoid::Document] self
    #
    # @since 0.2.0
    def update_attribute(attribute, value)
      # final implementation is in the Dynamoid::Validation module
    end

    # Update a single attribute, saving the object afterwards.
    #
    #   user.update_attribute!(:last_name, 'Tylor')
    #
    # Validation is skipped.
    #
    # If any of the +before_*+ callbacks throws +:abort+ the updating is
    # cancelled and +update_attribute!+ raises
    # +Dynamoid::Errors::RecordNotSaved+.
    #
    # Raises a +Dynamoid::Errors::UnknownAttribute+ exception if any of the
    # attributes is not on the model
    #
    # @param attribute [Symbol] attribute name to update
    # @param value [Object] the value to assign it
    # @return [Dynamoid::Document] self
    #
    # @since 0.2.0
    def update_attribute!(attribute, value)
      # final implementation is in the Dynamoid::Validation module
    end

    # Update a model.
    #
    # Doesn't run validation. Runs only +update+ callbacks. Reloads all attribute values.
    #
    # Accepts mandatory block in order to specify operations which will modify
    # attributes. Supports following operations: +add+, +delete+ and +set+.
    #
    # Operation +add+ just adds a value for numeric attributes and join
    # collections if attribute is a set.
    #
    # ```
    # user.update! do |u|
    #   u.add(age: 1, followers_count: 5)
    #   u.add(hobbies: ['skying', 'climbing'])
    # end
    # ```
    #
    # Operation +delete+ is applied to collection attribute types and
    # substructs one collection from another.
    #
    # ```
    # user.update! do |u|
    #   u.delete(hobbies: ['skying'])
    # end
    # ```
    #
    # Operation +set+ just changes an attribute value:
    #
    # ```
    # user.update! do |u|
    #   u.set(age: 21)
    # end
    # ```
    #
    # All the operations work like +ADD+, +DELETE+ and +PUT+ actions supported
    # by +AttributeUpdates+
    # {parameter}[https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/LegacyConditionalParameters.AttributeUpdates.html]
    # of +UpdateItem+ operation.
    #
    # It's atomic operations. So adding or deleting elements in a collection
    # or incrementing or decrementing a numeric field is atomic and does not
    # interfere with other write requests.
    #
    # Can update a model conditionaly:
    #
    # ```
    # user.update!(if: { age: 20 }) do |u|
    #   u.add(age: 1)
    # end
    # ```
    #
    # To check if some attribute (or attributes) isn't stored in a DynamoDB
    # item (e.g. it wasn't set explicitly) there is another condition -
    # +unless_exists+:
    #
    # ```
    # user = User.create(name: 'Tylor')
    # user.update!(unless_exists: [:age]) do |u|
    #   u.set(age: 18)
    # end
    # ```
    #
    # If a document doesn't meet conditions it raises
    # +Dynamoid::Errors::StaleObjectError+ exception.
    #
    # If any of the +before_*+ callbacks throws +:abort+ the updating is
    # cancelled and +update!+ raises +Dynamoid::Errors::RecordNotSaved+.
    #
    # It will increment the +lock_version+ attribute if a table has the column,
    # but will not check it. Thus, a concurrent +save+ call will never cause an
    # +update!+ to fail, but an +update!+ may cause a concurrent +save+ to
    # fail.
    #
    # @param conditions [Hash] Conditions on model attributes to make a conditional update (optional)
    # @raise [Dynamoid::Errors::StaleObjectError] if the document does not meet the specified conditions or no longer exists
    # @raise [Dynamoid::Errors::RecordNotSaved] if an +update+ callback aborts the update
    # @return [Dynamoid::Document] self
    def update!(conditions = {})
      aborted = true

      run_callbacks(:update) do
        aborted = false
        options = {}
        if range_key
          value = read_attribute(range_key)
          attribute_options = self.class.attributes[range_key]
          options[:range_key] = Dumping.dump_field(value, attribute_options)
        end

        begin
          table_name = self.class.table_name
          partition_key_dumped = Dumping.dump_field(hash_key, self.class.attributes[self.class.hash_key])
          conditions = conditions.dup
          conditions[:if] ||= {}
          conditions[:if][self.class.hash_key] = partition_key_dumped
          if self.class.range_key
            sort_key_dumped = Dumping.dump_field(range_value, self.class.attributes[self.class.range_key])
            conditions[:if][self.class.range_key] = sort_key_dumped
          end

          update_item_options = options.merge(conditions: conditions)

          new_attrs = Dynamoid.adapter.update_item(table_name, partition_key_dumped, update_item_options) do |u|
            item_updater = ItemUpdaterWithDumping.new(self.class, u)

            item_updater.add(lock_version: 1) if self.class.attributes[:lock_version]

            if self.class.timestamps_enabled?
              item_updater.set(updated_at: DateTime.now.in_time_zone(Time.zone))
            end

            yield u
          end
          load(Undumping.undump_attributes(new_attrs, self.class.attributes))
        rescue Dynamoid::Errors::ConditionalCheckFailedException
          # exception may be raised either because of failed user provided conditions
          # or because of conditions on partition and sort keys. We cannot
          # distinguish these two cases.
          raise Dynamoid::Errors::StaleObjectError.new(self, 'update')
        end
      end

      if aborted
        raise Dynamoid::Errors::RecordNotSaved, self
      end

      self
    end

    # Update a model.
    #
    # Doesn't run validation. Runs only +update+ callbacks. Reloads all attribute values.
    #
    # Accepts mandatory block in order to specify operations which will modify
    # attributes. Supports following operations: +add+, +delete+ and +set+.
    #
    # Operation +add+ just adds a value for numeric attributes and join
    # collections if attribute is a set.
    #
    # ```
    # user.update do |u|
    #   u.add(age: 1, followers_count: 5)
    #   u.add(hobbies: ['skying', 'climbing'])
    # end
    # ```
    #
    # Operation +delete+ is applied to collection attribute types and
    # substructs one collection from another.
    #
    # ```
    # user.update do |u|
    #   u.delete(hobbies: ['skying'])
    # end
    # ```
    #
    # If it's applied to a scalar attribute then the item's attribute is
    # removed at all:
    #
    # ```
    # user.update do |u|
    #   u.delete(age: nil)
    # end
    # ```
    #
    # or even without useless value at all:
    #
    # ```
    # user.update do |u|
    #   u.delete(:age)
    # end
    # ```
    #
    # Operation +set+ just changes an attribute value:
    #
    # ```
    # user.update do |u|
    #   u.set(age: 21)
    # end
    # ```
    #
    # All the operations works like +ADD+, +DELETE+ and +PUT+ actions supported
    # by +AttributeUpdates+
    # {parameter}[https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/LegacyConditionalParameters.AttributeUpdates.html]
    # of +UpdateItem+ operation.
    #
    # Can update a model conditionaly:
    #
    # ```
    # user.update(if: { age: 20 }) do |u|
    #   u.add(age: 1)
    # end
    # ```
    #
    # To check if some attribute (or attributes) isn't stored in a DynamoDB
    # item (e.g. it wasn't set explicitly) there is another condition -
    # +unless_exists+:
    #
    # ```
    # user = User.create(name: 'Tylor')
    # user.update(unless_exists: [:age]) do |u|
    #   u.set(age: 18)
    # end
    # ```
    #
    # If a document doesn't meet conditions or any of the +before_*+ callbacks
    # throws +:abort+ it just returns +false+. Otherwise it returns +true+.
    #
    # It will increment the +lock_version+ attribute if a table has the column,
    # but will not check it. Thus, a concurrent +save+ call will never cause an
    # +update!+ to fail, but an +update!+ may cause a concurrent +save+ to
    # fail.
    #
    # @param conditions [Hash] Conditions on model attributes to make a conditional update (optional)
    # @return [true|false] - whether conditions are met and updating is successful
    def update(conditions = {}, &block)
      update!(conditions, &block)
      true
    rescue Dynamoid::Errors::StaleObjectError, Dynamoid::Errors::RecordNotSaved
      false
    end

    # Change numeric attribute value.
    #
    # Initializes attribute to zero if +nil+ and adds the specified value (by
    # default is 1). Only makes sense for number-based attributes.
    #
    #   user.increment(:followers_count)
    #   user.increment(:followers_count, 2)
    #
    # @param attribute [Symbol] attribute name
    # @param by [Numeric] value to add (optional)
    # @return [Dynamoid::Document] self
    def increment(attribute, by = 1)
      self[attribute] ||= 0
      self[attribute] += by
      self
    end

    # Change numeric attribute value and save a model.
    #
    # Initializes attribute to zero if +nil+ and adds the specified value (by
    # default is 1). Only makes sense for number-based attributes.
    #
    #   user.increment!(:followers_count)
    #   user.increment!(:followers_count, 2)
    #
    # Only `attribute` is saved. The model itself is not saved. So any other
    # modified attributes will still be dirty. Validations and callbacks are
    # skipped.
    #
    # When `:touch` option is passed the timestamp columns are updating. If
    # attribute names are passed, they are updated along with updated_at
    # attribute:
    #
    #   user.increment!(:followers_count, touch: true)
    #   user.increment!(:followers_count, touch: :viewed_at)
    #   user.increment!(:followers_count, touch: [:viewed_at, :accessed_at])
    #
    # @param attribute [Symbol] attribute name
    # @param by [Numeric] value to add (optional)
    # @param touch [true | Symbol | Array<Symbol>] to update update_at attribute and optionally the specified ones
    # @return [Dynamoid::Document] self
    def increment!(attribute, by = 1, touch: nil)
      increment(attribute, by)
      change = read_attribute(attribute) - (attribute_was(attribute) || 0)

      if touch
        run_callbacks :touch do
          self.class.inc(hash_key, range_value, attribute => change, touch: touch)
          clear_attribute_changes(attribute)
        end
      else
        self.class.inc(hash_key, range_value, attribute => change, touch: touch)
        clear_attribute_changes(attribute)
      end

      self
    end

    # Change numeric attribute value.
    #
    # Initializes attribute to zero if +nil+ and subtracts the specified value
    # (by default is 1). Only makes sense for number-based attributes.
    #
    #   user.decrement(:followers_count)
    #   user.decrement(:followers_count, 2)
    #
    # @param attribute [Symbol] attribute name
    # @param by [Numeric] value to subtract (optional)
    # @return [Dynamoid::Document] self
    def decrement(attribute, by = 1)
      increment(attribute, -by)
    end

    # Change numeric attribute value and save a model.
    #
    # Initializes attribute to zero if +nil+ and subtracts the specified value
    # (by default is 1). Only makes sense for number-based attributes.
    #
    #   user.decrement!(:followers_count)
    #   user.decrement!(:followers_count, 2)
    #
    # Only `attribute` is saved. The model itself is not saved. So any other
    # modified attributes will still be dirty. Validations and callbacks are
    # skipped.
    #
    # When `:touch` option is passed the timestamp columns are updating. If
    # attribute names are passed, they are updated along with updated_at
    # attribute:
    #
    #   user.decrement!(:followers_count, touch: true)
    #   user.decrement!(:followers_count, touch: :viewed_at)
    #   user.decrement!(:followers_count, touch: [:viewed_at, :accessed_at])
    #
    # @param attribute [Symbol] attribute name
    # @param by [Numeric] value to subtract (optional)
    # @param touch [true | Symbol | Array<Symbol>] to update update_at attribute and optionally the specified ones
    # @return [Dynamoid::Document] self
    def decrement!(attribute, by = 1, touch: nil)
      increment!(attribute, -by, touch: touch)
    end

    # Delete a model.
    #
    # Runs callbacks.
    #
    # Supports optimistic locking with the +lock_version+ attribute and doesn't
    # delete a model if it's already changed.
    #
    # Returns +self+ if deleted successfully and +false+ otherwise.
    #
    # Raises +Dynamoid::Errors::MissingHashKey+ if a partition key has value
    # +nil+ and raises +Dynamoid::Errors::MissingRangeKey+ if a sort key is
    # required but has value +nil+.
    #
    # @return [Dynamoid::Document|false] whether deleted successfully
    # @since 0.2.0
    def destroy
      run_callbacks(:destroy) do
        delete
        @destroyed = true
      end

      @destroyed ? self : false
    end

    # Delete a model.
    #
    # Runs callbacks.
    #
    # Supports optimistic locking with the +lock_version+ attribute and doesn't
    # delete a model if it's already changed.
    #
    # Raises +Dynamoid::Errors::RecordNotDestroyed+ exception if model deleting
    # failed.
    #
    # Raises +Dynamoid::Errors::MissingHashKey+ if a partition key has value
    # +nil+ and raises +Dynamoid::Errors::MissingRangeKey+ if a sort key is
    # required but has value +nil+.
    def destroy!
      destroy || (raise Dynamoid::Errors::RecordNotDestroyed, self)
    end

    # Delete a model.
    #
    # Supports optimistic locking with the +lock_version+ attribute and doesn't
    # delete a model if it's already changed.
    #
    # Raises +Dynamoid::Errors::StaleObjectError+ exception if cannot delete a
    # model.
    #
    # Raises +Dynamoid::Errors::MissingHashKey+ if a partition key has value
    # +nil+ and raises +Dynamoid::Errors::MissingRangeKey+ if a sort key is
    # required but has value +nil+.
    #
    # @return [Dynamoid::Document] self
    # @since 0.2.0
    def delete
      raise Dynamoid::Errors::MissingHashKey if hash_key.nil?
      raise Dynamoid::Errors::MissingRangeKey if self.class.range_key? && range_value.nil?

      options = range_key ? { range_key: Dumping.dump_field(read_attribute(range_key), self.class.attributes[range_key]) } : {}
      partition_key_dumped = Dumping.dump_field(hash_key, self.class.attributes[self.class.hash_key])

      # Add an optimistic locking check if the lock_version column exists
      if self.class.attributes[:lock_version]
        conditions = { if: {} }
        conditions[:if][:lock_version] =
          if changes[:lock_version].nil?
            lock_version
          else
            changes[:lock_version][0]
          end
        options[:conditions] = conditions
      end

      @destroyed = true

      Dynamoid.adapter.delete(self.class.table_name, partition_key_dumped, options)

      self.class.associations.each_key do |name|
        send(name).disassociate_source
      end

      self
    rescue Dynamoid::Errors::ConditionalCheckFailedException
      @destroyed = false
      raise Dynamoid::Errors::StaleObjectError.new(self, 'delete')
    end
  end
end
