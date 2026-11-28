# frozen_string_literal: true

require 'spec_helper'

describe Dynamoid::Transactions::Mutation, '#save' do # rubocop:disable RSpec/MultipleDescribes
  let(:klass) do
    new_class do
      field :name
    end
  end

  let(:klass_with_composite_key) do
    new_class do
      range :age, :integer
      field :name
    end
  end

  let(:klass_with_validation) do
    new_class do
      field :name
      validates :name, length: { minimum: 4 }
    end
  end

  let(:klass_with_all_callbacks) do
    new_class do
      field :name

      before_validation { ScratchPad << 'run before_validation' }
      after_validation { ScratchPad << 'run after_validation' }

      before_create { ScratchPad << 'run before_create' }
      after_create { ScratchPad << 'run after_create' }
      around_create :around_create_callback

      before_update { ScratchPad << 'run before_update' }
      after_update { ScratchPad << 'run after_update' }
      around_update :around_update_callback

      before_save { ScratchPad << 'run before_save' }
      after_save { ScratchPad << 'run after_save' }
      around_save :around_save_callback

      def around_create_callback
        ScratchPad << 'start around_create'
        yield
        ScratchPad << 'finish around_create'
      end

      def around_update_callback
        ScratchPad << 'start around_update'
        yield
        ScratchPad << 'finish around_update'
      end

      def around_save_callback
        ScratchPad << 'start around_save'
        yield
        ScratchPad << 'finish around_save'
      end
    end
  end

  it 'persists a new model' do
    klass.create_table
    obj = klass.new(name: 'Alex')

    expect {
      described_class.execute do |txn|
        txn.save obj
      end
    }.to change(klass, :count).by(1)

    obj_loaded = klass.find(obj.id)
    expect(obj_loaded.name).to eql 'Alex'
    expect(obj).to be_persisted
    expect(obj).not_to be_changed
  end

  it 'persists changes in already persisted model' do
    obj = klass.create!(name: 'Alex')
    obj.name = 'Alex [Updated]'

    described_class.execute do |txn|
      txn.save obj
    end

    obj_loaded = klass.find(obj.id)
    expect(obj_loaded.name).to eql 'Alex [Updated]'
    expect(obj).not_to be_changed
  end

  it 'assigns id immediately at model creation' do
    klass.create_table
    obj = klass.new(name: 'Alex')
    id = nil

    described_class.execute do |txn|
      txn.save obj
      id = obj.id
    end

    expect(id).to be_present
    expect(id).to eql obj.id
  end

  describe 'primary key schema' do
    context 'with simple primary key' do
      it 'persists a new model' do
        klass.create_table
        obj = klass.new

        expect {
          described_class.execute do |txn|
            txn.save obj
          end
        }.to change(klass, :count).by(1)
      end

      it 'persists changes in already persisted model' do
        obj = klass.create!(name: 'Alex')

        expect {
          obj.name = 'Alex [Updated]'
          described_class.execute do |txn|
            txn.save obj
          end
        }.to change { klass.find(obj.id).name }.to('Alex [Updated]')
      end
    end

    context 'with composite key' do
      it 'persists a new model' do
        klass_with_composite_key.create_table
        obj = klass_with_composite_key.new(age: 3)

        expect {
          described_class.execute do |txn|
            txn.save obj
          end
        }.to change(klass_with_composite_key, :count).by(1)
      end

      it 'persists changes in already persisted model' do
        obj = klass_with_composite_key.create!(name: 'Alex', age: 3)

        expect {
          obj.name = 'Alex [Updated]'
          described_class.execute do |txn|
            txn.save obj
          end
        }.to change { obj.reload.name }.to('Alex [Updated]')
      end
    end
  end

  describe 'partition key value' do
    it 'generates partition key for a new model' do
      klass.create_table
      obj = klass.new

      described_class.execute do |txn|
        txn.save obj
      end

      expect(obj.id).to be_present
      expect(raw_attributes(obj)[:id]).to eql obj.id
    end

    it 'does not override specified partition key for new model' do
      klass.create_table
      obj = klass.new(id: '1024')

      expect {
        described_class.execute do |txn|
          txn.save obj
        end
      }.not_to change { obj.id }
    end

    it 'does not override partition key for persisted model' do
      obj = klass.create
      obj.name = 'Alex'

      expect {
        described_class.execute do |txn|
          txn.save obj
        end
      }.not_to change { obj.id }
    end
  end

  describe 'primary key validation' do
    context 'with simple primary key' do
      context 'when new model' do
        it 'requires partition key to be specified if its type is not :string' do
          klass = new_class(partition_key: { name: :id, type: :integer }) do
            field :name
          end
          klass.create_table
          obj = klass.new(id: nil, name: 'Alex')

          expect {
            described_class.execute do |txn|
              txn.save obj
            end
          }.to raise_exception(Dynamoid::Errors::MissingHashKey)
          expect(obj.id).to be_nil
        end
      end

      context 'with persisted model' do
        it 'requires partition key to be specified' do
          obj = klass.create!(name: 'Alex')
          obj.id = nil
          obj.name = 'Alex [Updated]'

          expect {
            described_class.execute do |txn|
              txn.save obj
            end
          }.to raise_exception(Dynamoid::Errors::MissingHashKey)
        end
      end
    end

    context 'with composite key' do
      context 'when new model' do
        it 'requires partition key to be specified if its type is not :string' do
          klass = new_class(partition_key: { name: :id, type: :integer }) do
            range :age, :integer
            field :name
          end
          klass.create_table
          obj = klass.new(id: nil, age: 3, name: 'Alex')

          expect {
            described_class.execute do |txn|
              txn.save obj
            end
          }.to raise_exception(Dynamoid::Errors::MissingHashKey)
          expect(obj.id).to be_nil
        end

        it 'requires sort key to be specified' do
          obj = klass_with_composite_key.new name: 'Alex', age: nil

          expect {
            described_class.execute do |txn|
              txn.save obj
            end
          }.to raise_exception(Dynamoid::Errors::MissingRangeKey)
        end
      end

      context 'with persisted model' do
        it 'requires partition key to be specified' do
          obj = klass_with_composite_key.create!(name: 'Alex', age: 3)
          obj.id = nil
          obj.name = 'Alex [Updated]'

          expect {
            described_class.execute do |txn|
              txn.save obj
            end
          }.to raise_exception(Dynamoid::Errors::MissingHashKey)
        end

        it 'requires sort key to be specified' do
          obj = klass_with_composite_key.create!(name: 'Alex', age: 3)
          obj.age = nil
          obj.name = 'Alex [Updated]'

          expect {
            described_class.execute do |txn|
              txn.save obj
            end
          }.to raise_exception(Dynamoid::Errors::MissingRangeKey)
        end
      end
    end
  end

  describe 'optimistic locking' do
    let(:klass) do
      new_class do
        field :name
        field :lock_version, :integer
      end
    end

    before do
      klass.create_table
    end

    it 'rolls back a transaction when concurrent update happens' do
      obj = klass.create!(name: 'Original') # lock_version: 1

      obj2 = klass.find(obj.id)
      obj2.update_attributes!(name: 'Concurrent Update') # lock_version: 1 -> 2

      expect {
        klass.transaction do |t|
          obj.name = 'My Update'
          t.save(obj)
        end
      }.to raise_error(Aws::DynamoDB::Errors::TransactionCanceledException)
    end

    it 'initializes lock_version with value 1 when saving a new model' do
      obj = klass.new(name: 'Original')
      klass.transaction do |t|
        t.save(obj)
      end

      expect(obj.lock_version).to eq(1)
      expect(klass.find(obj.id).lock_version).to eq(1)
    end

    it 'increments lock_version when updating an existing model' do
      obj = klass.create!(name: 'Original')
      expect(obj.lock_version).to eq(1)

      klass.transaction do |t|
        obj.name = 'Updated'
        t.save(obj)
      end

      expect(obj.lock_version).to eq(2)
      expect(obj.reload.lock_version).to eq(2)
    end

    it 'preserves given value of lock_version' do
      obj = klass.create!(name: 'Original')
      expect(obj.lock_version).to eq(1)

      klass.transaction do |t|
        obj.lock_version = 500
        t.save(obj)
      end

      expect(obj.lock_version).to eq(500)
      expect(obj.reload.lock_version).to eq(500)
    end

    it 'preserves given nil value of lock_version' do
      obj = klass.create!(name: 'Original')
      expect(obj.lock_version).to eq(1)

      klass.transaction do |t|
        obj.lock_version = nil
        t.save(obj)
      end

      expect(obj.lock_version).to be_nil
      expect(obj.reload.lock_version).to be_nil
    end

    it 'preserves persisted nil value of lock_version' do
      obj = klass.create!(name: 'Original')
      obj.update_attributes!(lock_version: nil)

      klass.transaction do |t|
        obj.name = 'Updated'
        t.save(obj)
      end

      expect(obj.lock_version).to be_nil
      expect(obj.reload.lock_version).to be_nil
    end

    it 'skips optimistic locking when lock_version is nil' do
      obj = klass.create!(name: 'Original') # lock_version: 1
      obj.update_attributes!(lock_version: nil) # lock_version: 1 -> nil
      expect(obj.reload.lock_version).to be_nil

      obj = klass.find(obj.id)
      obj2 = klass.find(obj.id)

      obj.update_attributes!(name: 'Concurrent Update')
      expect(obj.lock_version).to be_nil

      klass.transaction do |t|
        obj2.name = 'My Update'
        t.save(obj2)
      end

      expect(obj2.lock_version).to be_nil
      expect(obj2.reload.lock_version).to be_nil
      expect(obj2.reload.name).to eq('My Update')
    end
  end

  describe 'timestamps' do
    context 'when new model' do
      before do
        klass.create_table
      end

      it 'sets created_at and updated_at if Config.timestamps=true', config: { timestamps: true } do
        travel 1.hour do
          time_now = Time.now
          obj = klass.new

          described_class.execute do |txn|
            txn.save obj
          end

          obj.reload
          expect(obj.created_at.to_i).to eql time_now.to_i
          expect(obj.updated_at.to_i).to eql time_now.to_i
        end
      end

      it 'uses provided values of created_at and updated_at if Config.timestamps=true', config: { timestamps: true } do
        travel 1.hour do
          created_at = updated_at = Time.now
          obj = klass.new(created_at: created_at, updated_at: updated_at)

          described_class.execute do |txn|
            txn.save obj
          end

          obj.reload
          expect(obj.created_at.to_i).to eql created_at.to_i
          expect(obj.updated_at.to_i).to eql updated_at.to_i
        end
      end

      it 'does not raise error if Config.timestamps=false', config: { timestamps: false } do
        expect {
          described_class.execute do |txn|
            txn.save klass.new(name: 'Alex')
          end
        }.not_to raise_error
      end

      it 'does not raise error if no changes and Config.timestamps=false', config: { timestamps: false } do
        expect {
          described_class.execute do |txn|
            txn.save klass.new
          end
        }.not_to raise_error
      end
    end

    context 'when already created model' do
      it 'sets updated_at if Config.timestamps=true', config: { timestamps: true } do
        obj = klass.create!

        travel 1.hour do
          time_now = Time.now
          obj.name = 'Alex [Updated]'

          described_class.execute do |txn|
            txn.save obj
          end

          obj.reload
          expect(obj.updated_at.to_i).to eql time_now.to_i
        end
      end

      it 'uses provided values of created_at and updated_at if Config.timestamps=true', config: { timestamps: true } do
        obj = klass.create!

        travel 1.hour do
          created_at = updated_at = Time.now

          obj.created_at = created_at
          obj.updated_at = updated_at

          described_class.execute do |txn|
            txn.save obj
          end

          obj.reload
          expect(obj.created_at.to_i).to eql created_at.to_i
          expect(obj.updated_at.to_i).to eql updated_at.to_i
        end
      end

      it 'does not raise error if Config.timestamps=false', config: { timestamps: false } do
        obj = klass.create!
        obj.name = 'Alex [Updated]'

        expect {
          described_class.execute do |txn|
            txn.save obj
          end
        }.not_to raise_error
      end

      it 'does not raise error if no changes and Config.timestamps=false', config: { timestamps: false } do
        obj = klass.create!

        expect {
          described_class.execute do |txn|
            txn.save obj
          end
        }.not_to raise_error
      end
    end
  end

  context 'when `touch: false` option passed' do
    it 'does not update updated_at attribute' do
      obj = klass.create!
      updated_at = obj.updated_at

      travel 1.minute do
        obj.name = 'foo'

        described_class.execute do |txn|
          txn.save obj, touch: false
        end
      end

      expect(obj.updated_at).to eq updated_at
      expect(klass.find(obj.id).updated_at.to_i).to eql updated_at.to_i
    end

    it 'sets updated_at attribute for a new record' do
      klass.create_table
      obj = klass.new(name: 'foo')

      described_class.execute do |txn|
        txn.save obj, touch: false
      end

      expect(klass.find(obj.id).updated_at).to be_present
    end
  end

  describe 'validation' do
    context 'when new model' do
      before do
        klass_with_validation.create_table
      end

      it 'persists a valid model' do
        obj = klass_with_validation.new(name: 'oneone')
        expect(obj.valid?).to eql true

        described_class.execute do |txn|
          txn.save obj
        end

        obj_loaded = klass_with_validation.find(obj.id)
        expect(obj_loaded.name).to eql 'oneone'

        expect(obj).to be_persisted
        expect(obj).not_to be_changed
      end

      it 'does not persist invalid model' do
        obj = klass_with_validation.new(name: 'one')
        expect(obj.valid?).to eql false

        expect {
          described_class.execute do |txn|
            txn.save obj
          end
        }.not_to change(klass_with_validation, :count)

        expect(obj).not_to be_persisted
        expect(obj).to be_changed
      end

      context 'when validate: false option' do
        it 'persists an invalid model' do
          obj = klass_with_validation.new(name: 'one')
          expect(obj.valid?).to eql false

          expect {
            described_class.execute do |txn|
              txn.save obj, validate: false
            end
          }.to change(klass_with_validation, :count).by(1)

          obj_loaded = klass_with_validation.find(obj.id)
          expect(obj_loaded.name).to eql 'one'

          expect(obj).to be_persisted
          expect(obj).not_to be_changed
        end
      end

      it 'returns true when model valid' do
        obj = klass_with_validation.new(name: 'oneone')
        expect(obj.valid?).to eql true

        result = nil
        described_class.execute do |txn|
          result = txn.save(obj)
        end

        expect(result).to eql true
      end

      it 'returns false when model invalid' do
        obj = klass_with_validation.new(name: 'one')
        expect(obj.valid?).to eql false

        result = nil
        described_class.execute do |txn|
          result = txn.save(obj)
        end

        expect(result).to eql false
      end

      it 'does not roll back the whole transaction when a model to be created is invalid' do
        obj_invalid = klass_with_validation.new(name: 'one')
        obj_valid = klass_with_validation.new(name: 'twotwo')

        expect(obj_valid.valid?).to eql true
        expect(obj_invalid.valid?).to eql false

        expect {
          described_class.execute do |txn|
            txn.save obj_invalid
            txn.save obj_valid
          end
        }.to change(klass_with_validation, :count).by(1)

        expect(klass_with_validation.all.map(&:id)).to contain_exactly(obj_valid.id)
      end
    end

    context 'when already persisted model' do
      it 'persists a valid model' do
        obj = klass_with_validation.create!(name: 'oneone')
        obj.name = 'twotwo'
        expect(obj.valid?).to eql true

        described_class.execute do |txn|
          txn.save obj
        end

        obj_loaded = klass_with_validation.find(obj.id)
        expect(obj_loaded.name).to eql 'twotwo'

        expect(obj).to be_persisted
        expect(obj).not_to be_changed
      end

      it 'does not persist invalid model' do
        obj = klass_with_validation.create!(name: 'oneone')
        obj.name = 'one'
        expect(obj.valid?).to eql false

        expect {
          described_class.execute do |txn|
            txn.save obj
          end
        }.not_to change(klass_with_validation, :count)

        expect(obj).to be_persisted
        expect(obj).to be_changed
      end

      context 'when validate: false option' do
        it 'persists an invalid model' do
          obj = klass_with_validation.create!(name: 'oneone')
          obj.name = 'one'
          expect(obj.valid?).to eql false

          described_class.execute do |txn|
            txn.save obj, validate: false
          end

          obj_loaded = klass_with_validation.find(obj.id)
          expect(obj_loaded.name).to eql 'one'

          expect(obj).to be_persisted
          expect(obj).not_to be_changed
        end
      end

      it 'returns true when model valid' do
        obj = klass_with_validation.create!(name: 'oneone')
        obj.name = 'oneone [Updated]'
        expect(obj.valid?).to eql true

        result = nil
        described_class.execute do |txn|
          result = txn.save obj
        end

        expect(result).to eql true
      end

      it 'returns false when model invalid' do
        obj = klass_with_validation.create!(name: 'oneone')
        obj.name = 'one'
        expect(obj.valid?).to eql false

        result = nil
        described_class.execute do |txn|
          result = txn.save obj
        end

        expect(result).to eql false
      end

      it 'does not roll back the whole transaction when a model to be saved is invalid' do
        obj_invalid = klass_with_validation.create!(name: 'oneone')
        obj_valid = klass_with_validation.create!(name: 'twotwo')

        obj_invalid.name = 'one'
        obj_valid.name = 'twotwotwo'
        expect(obj_valid.valid?).to eql true
        expect(obj_invalid.valid?).to eql false

        described_class.execute do |txn|
          txn.save obj_invalid
          txn.save obj_valid
        end

        expect(obj_valid.reload.name).to eql 'twotwotwo'
        expect(obj_invalid.reload.name).to eql 'oneone'
      end
    end
  end

  context 'when a callback aborts saving' do
    it 'aborts creation and returns false if callback throws :abort' do
      if ActiveSupport.version < Gem::Version.new('5.0')
        skip "Rails 4.x and below don't support aborting with `throw :abort`"
      end

      klass = new_class do
        field :name
        before_create { throw :abort }
      end
      klass.create_table
      obj = klass.new(name: 'Alex')

      expect {
        described_class.execute do |txn|
          txn.save obj
        end
      }.not_to change { klass.count }

      expect(obj).not_to be_persisted
      expect(obj).to be_changed
    end

    it 'aborts updating and returns false if callback throws :abort' do
      if ActiveSupport.version < Gem::Version.new('5.0')
        skip "Rails 4.x and below don't support aborting with `throw :abort`"
      end

      klass = new_class do
        field :name
        before_update { throw :abort }
      end
      obj = klass.create!(name: 'Alex')
      obj.name = 'Alex [Updated]'
      result = nil

      expect {
        described_class.execute do |txn|
          result = txn.save obj
        end
      }.not_to change { klass.find(obj.id).name }

      expect(result).to eql false
      expect(obj).to be_changed
    end

    it 'does not roll back the transaction when a model creation aborted by a callback' do
      if ActiveSupport.version < Gem::Version.new('5.0')
        skip "Rails 4.x and below don't support aborting with `throw :abort`"
      end

      klass_with_callback = new_class do
        field :name
        before_create { throw :abort }
      end
      klass = new_class do
        field :name
      end
      klass_with_callback.create_table
      klass.create_table

      obj = klass.new(name: 'Michael')
      obj_with_callback = klass_with_callback.new(name: 'Alex')

      expect {
        described_class.execute do |txn|
          txn.save obj
          txn.save obj_with_callback
        end
      }.to change { klass.count }.by(1)

      expect(obj).to be_persisted
      expect(klass.exists?(obj.id)).to eql true
      expect(obj_with_callback).not_to be_persisted
      expect(obj_with_callback).to be_changed
    end

    it 'does not roll back the transaction when a model updating aborted by a callback' do
      if ActiveSupport.version < Gem::Version.new('5.0')
        skip "Rails 4.x and below don't support aborting with `throw :abort`"
      end

      klass_with_callback = new_class do
        field :name
        before_update { throw :abort }
      end
      klass = new_class do
        field :name
      end
      klass_with_callback.create_table
      klass.create_table

      obj = klass.new(name: 'Michael')
      obj_with_callback = klass_with_callback.create!(name: 'Alex')
      obj_with_callback.name = 'Alex [Updated]'

      expect {
        described_class.execute do |txn|
          txn.save obj
          txn.save obj_with_callback
        end
      }.to change { klass.count }.by(1)

      expect(obj).to be_persisted
      expect(klass.exists?(obj.id)).to eql true
      expect(obj_with_callback).to be_changed
    end
  end

  it 'rolls back the transaction when id of a model to create is not unique' do
    existing = klass.create!(name: 'Alex')
    obj = klass.new(name: 'Alex', id: existing.id)
    obj_to_create = nil

    expect {
      described_class.execute do |txn|
        txn.save obj
        obj_to_create = txn.create klass, name: 'Michael'
      end
    }.to raise_error(Aws::DynamoDB::Errors::TransactionCanceledException)

    expect(klass.count).to eql 1
    expect(klass.all.to_a).to eql [existing]
    expect(obj).not_to be_persisted
    expect(obj).to be_changed
    expect(obj_to_create).not_to be_persisted
    expect(obj_to_create).to be_changed
  end

  it 'does not roll back the transaction when a model to update was concurrently deleted' do
    obj_deleted = klass.create!(name: 'one')
    klass.find(obj_deleted.id).delete
    obj_deleted.name = 'one [updated]'
    obj_to_create = nil

    expect {
      described_class.execute do |txn|
        txn.save obj_deleted
        obj_to_create = txn.create klass, name: 'two'
      end
    }.to change(klass, :count).by(2)

    expect(obj_to_create).to be_persisted
    expect(obj_to_create).not_to be_changed
  end

  it 'is marked as not persisted and is marked as changed at creation when the transaction rolled back' do
    obj = klass.new(name: 'Alex')

    expect {
      described_class.execute do |txn|
        txn.save obj
        raise 'trigger rollback'
      end
    }.to raise_error('trigger rollback')

    expect(obj).not_to be_persisted
    expect(obj).to be_changed
  end

  it 'is marked as changed at updating when the transaction rolled back' do
    obj = klass.create!(name: 'Alex')
    obj.name = 'Alex [Updated]'

    expect {
      described_class.execute do |txn|
        txn.save obj
        raise 'trigger rollback'
      end
    }.to raise_error('trigger rollback')

    expect(obj).to be_changed
  end

  context 'when primary key is of non-native DynamoDB type' do
    context 'when a new model' do
      it 'uses dumped value of partition key to update item' do
        klass = new_class(partition_key: { name: :published_on, type: :date }) do
          field :name
        end
        klass.create_table
        obj = klass.new(published_on: '2018-10-07'.to_date, name: 'Alex')

        described_class.execute do |txn|
          txn.save obj
        end

        obj_loaded = klass.find(obj.published_on)
        expect(obj_loaded.name).to eql 'Alex'
      end

      it 'uses dumped value of sort key to update item' do
        klass = new_class do
          range :activated_on, :date
          field :name
        end
        klass.create_table
        obj = klass.new(activated_on: Date.today, name: 'Alex')

        described_class.execute do |txn|
          txn.save obj
        end

        obj_loaded = klass.find(obj.id, range_key: obj.activated_on)
        expect(obj_loaded.name).to eql 'Alex'
      end
    end

    context 'when already persisted model' do
      it 'uses dumped value of partition key to update item' do
        klass = new_class(partition_key: { name: :published_on, type: :date }) do
          field :name
        end
        obj = klass.create!(published_on: '2018-10-07'.to_date, name: 'Alex')
        obj.name = 'Alex [Updated]'

        described_class.execute do |txn|
          txn.save obj
        end

        expect(obj.reload.name).to eql('Alex [Updated]')
      end

      it 'uses dumped value of sort key to update item' do
        klass = new_class do
          range :activated_on, :date
          field :name
        end
        obj = klass.create!(activated_on: Date.today, name: 'Alex')
        obj.name = 'Alex [Updated]'

        described_class.execute do |txn|
          txn.save obj
        end

        expect(obj.reload.name).to eql('Alex [Updated]')
      end
    end
  end

  describe 'callbacks' do
    before do
      ScratchPad.clear
    end

    context 'when new model' do
      it 'runs before_save callback' do
        klass_with_callback = new_class do
          before_save { ScratchPad.record 'run before_save' }
        end

        klass_with_callback.create_table
        obj = klass_with_callback.new

        described_class.execute do |txn|
          txn.save obj
        end

        expect(ScratchPad.recorded).to eql 'run before_save'
      end

      it 'runs after_save callbacks' do
        klass_with_callback = new_class do
          after_save { ScratchPad.record 'run after_save' }
        end

        klass_with_callback.create_table
        obj = klass_with_callback.new

        described_class.execute do |txn|
          txn.save obj
        end

        expect(ScratchPad.recorded).to eql 'run after_save'
      end

      it 'runs around_save callbacks' do
        klass_with_callback = new_class do
          around_save :around_save_callback

          def around_save_callback
            ScratchPad << 'start around_save'
            yield
            ScratchPad << 'finish around_save'
          end
        end

        klass_with_callback.create_table
        obj = klass_with_callback.new
        ScratchPad.record []

        described_class.execute do |txn|
          txn.save obj
        end

        expect(ScratchPad.recorded).to eql ['start around_save', 'finish around_save']
      end

      it 'runs before_validation callback' do
        klass_with_callback = new_class do
          before_validation { ScratchPad.record 'run before_validation' }
        end

        klass_with_callback.create_table
        obj = klass_with_callback.new

        described_class.execute do |txn|
          txn.save obj
        end

        expect(ScratchPad.recorded).to eql 'run before_validation'
      end

      it 'runs after_validation callback' do
        klass_with_callback = new_class do
          after_validation { ScratchPad.record 'run after_validation' }
        end

        klass_with_callback.create_table
        obj = klass_with_callback.new

        described_class.execute do |txn|
          txn.save obj
        end

        expect(ScratchPad.recorded).to eql 'run after_validation'
      end

      it 'runs before_create callback' do
        klass_with_callback = new_class do
          before_create { ScratchPad.record 'run before_create' }
        end

        klass_with_callback.create_table
        obj = klass_with_callback.new

        described_class.execute do |txn|
          txn.save obj
        end

        expect(ScratchPad.recorded).to eql 'run before_create'
      end

      it 'runs after_create callback' do
        klass_with_callback = new_class do
          after_create { ScratchPad.record 'run after_create' }
        end

        klass_with_callback.create_table
        obj = klass_with_callback.new

        described_class.execute do |txn|
          txn.save obj
        end

        expect(ScratchPad.recorded).to eql 'run after_create'
      end

      it 'runs around_create callback' do
        klass_with_callback = new_class do
          around_create :around_create_callback

          def around_create_callback
            ScratchPad << 'start around_create'
            yield
            ScratchPad << 'finish around_create'
          end
        end

        klass_with_callback.create_table
        obj = klass_with_callback.new
        ScratchPad.record []

        described_class.execute do |txn|
          txn.save obj
        end

        expect(ScratchPad.recorded).to eql ['start around_create', 'finish around_create']
      end

      it 'runs callbacks in the proper order' do
        klass_with_all_callbacks.create_table
        obj = klass_with_all_callbacks.new(name: 'Alex')
        ScratchPad.record []

        described_class.execute do |txn|
          txn.save obj
        end

        expect(ScratchPad.recorded).to eql [
          'run before_validation',
          'run after_validation',
          'run before_save',
          'start around_save',
          'run before_create',
          'start around_create',
          'finish around_create',
          'run after_create',
          'finish around_save',
          'run after_save'
        ]
      end

      it 'runs callbacks immediately' do
        klass_with_all_callbacks.create_table
        obj = klass_with_all_callbacks.new(name: 'Alex')
        callbacks = nil

        described_class.execute do |txn|
          txn.save obj

          callbacks = ScratchPad.recorded.dup
          ScratchPad.clear
        end

        expect(callbacks).to contain_exactly(
          'run before_validation',
          'run after_validation',
          'run before_save',
          'start around_save',
          'run before_create',
          'start around_create',
          'finish around_create',
          'run after_create',
          'finish around_save',
          'run after_save'
        )
        expect(ScratchPad.recorded).to eql []
      end

      it 'runs only validation callbacks and skips all the other when validation fails' do
        klass_with_all_callbacks_and_validation = new_class do
          field :name

          validates :name, presence: true

          before_validation { ScratchPad << 'run before_validation' }
          after_validation { ScratchPad << 'run after_validation' }

          before_create { ScratchPad << 'run before_create' }
          after_create { ScratchPad << 'run after_create' }
          around_create :around_create_callback

          before_update { ScratchPad << 'run before_update' }
          after_update { ScratchPad << 'run after_update' }
          around_update :around_update_callback

          before_save { ScratchPad << 'run before_save' }
          after_save { ScratchPad << 'run after_save' }
          around_save :around_save_callback

          def around_create_callback
            ScratchPad << 'start around_create'
            yield
            ScratchPad << 'finish around_create'
          end

          def around_update_callback
            ScratchPad << 'start around_update'
            yield
            ScratchPad << 'finish around_update'
          end

          def around_save_callback
            ScratchPad << 'start around_save'
            yield
            ScratchPad << 'finish around_save'
          end
        end

        klass_with_all_callbacks_and_validation.create_table
        obj = klass_with_all_callbacks_and_validation.new(name: '')
        ScratchPad.record []

        expect {
          described_class.execute do |txn|
            txn.save obj
          end
        }.not_to change { klass_with_all_callbacks_and_validation.count }

        expect(ScratchPad.recorded).to eql [
          'run before_validation',
          'run after_validation',
        ]
      end

      it 'skips *_validation callbacks when validate: false option specified and valid model' do
        klass_with_callbacks = new_class do
          before_validation { ScratchPad << 'run before_validation' }
          after_validation { ScratchPad << 'run after_validation' }

          field :name
          validates :name, presence: true
        end

        ScratchPad.record []
        klass_with_callbacks.create_table
        obj = klass_with_callbacks.new(name: 'Alex')

        described_class.execute do |txn|
          txn.save obj, validate: false
        end

        expect(ScratchPad.recorded).to eql []
      end

      it 'skips *_validation callbacks when validate: false option specified and invalid model' do
        klass_with_callbacks = new_class do
          before_validation { ScratchPad << 'run before_validation' }
          after_validation { ScratchPad << 'run after_validation' }

          field :name
          validates :name, presence: true
        end
        ScratchPad.record []
        klass_with_callbacks.create_table
        obj = klass_with_callbacks.new(name: '')

        described_class.execute do |txn|
          txn.save obj, validate: false
        end

        expect(ScratchPad.recorded).to eql []
      end

      it 'runs before and around callbacks before validating primary key' do
        klass_with_all_callbacks_and_composite_key = new_class do
          range :name

          before_validation { ScratchPad << 'run before_validation' }
          after_validation { ScratchPad << 'run after_validation' }

          before_create { ScratchPad << 'run before_create' }
          after_create { ScratchPad << 'run after_create' }
          around_create :around_create_callback

          before_update { ScratchPad << 'run before_update' }
          after_update { ScratchPad << 'run after_update' }
          around_update :around_update_callback

          before_save { ScratchPad << 'run before_save' }
          after_save { ScratchPad << 'run after_save' }
          around_save :around_save_callback

          def around_create_callback
            ScratchPad << 'start around_create'
            yield
            ScratchPad << 'finish around_create'
          end

          def around_update_callback
            ScratchPad << 'start around_update'
            yield
            ScratchPad << 'finish around_update'
          end

          def around_save_callback
            ScratchPad << 'start around_save'
            yield
            ScratchPad << 'finish around_save'
          end
        end

        klass_with_all_callbacks_and_composite_key.create_table
        obj = klass_with_all_callbacks_and_composite_key.new(name: nil)
        ScratchPad.record []

        expect {
          expect {
            described_class.execute do |txn|
              txn.save obj
            end
          }.to raise_exception(Dynamoid::Errors::MissingRangeKey)
        }.not_to change { klass_with_all_callbacks_and_composite_key.count }

        expect(ScratchPad.recorded).to eql [
          'run before_validation',
          'run after_validation',
          'run before_save',
          'start around_save',
          'run before_create',
          'start around_create',
        ]
      end

      it 'runs after_commit callbacks' do
        klass_with_callback = new_class do
          after_commit { ScratchPad << "after_commit #{id}" }
        end
        klass_with_callback.create_table
        obj = klass_with_callback.new(id: '1')
        ScratchPad.record []

        described_class.execute do |t|
          t.save(obj)
        end

        expect(ScratchPad.recorded).to contain_exactly('after_commit 1')
      end

      it 'runs after_rollback callbacks when exception is raised and aborts a transaction' do
        klass_with_callback = new_class do
          after_rollback { ScratchPad << "after_rollback #{id}" }
        end
        klass_with_callback.create_table
        obj = klass_with_callback.new(id: '1')
        ScratchPad.record []

        begin
          described_class.execute do |t|
            t.save(obj)
            raise 'error'
          end
        rescue StandardError => e
          expect(e.message).to eq('error')
        end

        expect(ScratchPad.recorded).to contain_exactly('after_rollback 1')
      end

      it 'runs after_rollback callbacks when a transaction is rolled back' do
        klass_with_callback = new_class do
          after_rollback { ScratchPad << "after_rollback #{id}" }
        end
        klass_with_callback.create_table

        klass.create(id: 'unique_id')

        obj = klass_with_callback.new(id: '1')
        ScratchPad.record []

        begin
          described_class.execute do |t|
            t.save(obj)
            t.create klass, id: 'unique_id' # triggers rollback
          end
        rescue Aws::DynamoDB::Errors::TransactionCanceledException
          # ignore
        end

        expect(ScratchPad.recorded).to contain_exactly('after_rollback 1')
      end
    end

    context 'with persisted model' do
      it 'runs before_save callback' do
        klass_with_callback = new_class do
          field :name
          before_save { ScratchPad.record 'run before_save' }
        end

        obj = klass_with_callback.create!(name: 'Alex')
        obj.name = 'Bob'

        described_class.execute do |txn|
          txn.save obj
        end

        expect(ScratchPad.recorded).to eql 'run before_save'
      end

      it 'runs after_save callbacks' do
        klass_with_callback = new_class do
          field :name
          after_save { ScratchPad.record 'run after_save' }
        end

        obj = klass_with_callback.create!(name: 'Alex')
        obj.name = 'Bob'

        described_class.execute do |txn|
          txn.save obj
        end

        expect(ScratchPad.recorded).to eql 'run after_save'
      end

      it 'runs around_save callbacks' do
        klass_with_callback = new_class do
          field :name
          around_save :around_save_callback

          def around_save_callback
            ScratchPad << 'start around_save'
            yield
            ScratchPad << 'finish around_save'
          end
        end

        obj = klass_with_callback.create!(name: 'Alex')
        obj.name = 'Bob'
        ScratchPad.record []

        described_class.execute do |txn|
          txn.save obj
        end

        expect(ScratchPad.recorded).to eql ['start around_save', 'finish around_save']
      end

      it 'runs before_validation callback' do
        klass_with_callback = new_class do
          field :name
          before_validation { ScratchPad.record 'run before_validation' }
        end

        obj = klass_with_callback.create!(name: 'Alex')
        obj.name = 'Bob'

        described_class.execute do |txn|
          txn.save obj
        end

        expect(ScratchPad.recorded).to eql 'run before_validation'
      end

      it 'runs after_validation callback' do
        klass_with_callback = new_class do
          field :name
          after_validation { ScratchPad.record 'run after_validation' }
        end

        obj = klass_with_callback.create!(name: 'Alex')
        obj.name = 'Bob'

        described_class.execute do |txn|
          txn.save obj
        end

        expect(ScratchPad.recorded).to eql 'run after_validation'
      end

      it 'runs before_update callback' do
        klass_with_callback = new_class do
          field :name
          before_update { ScratchPad.record 'run before_update' }
        end

        obj = klass_with_callback.create!(name: 'Alex')
        obj.name = 'Bob'

        described_class.execute do |txn|
          txn.save obj
        end

        expect(ScratchPad.recorded).to eql 'run before_update'
      end

      it 'runs after_update callback' do
        klass_with_callback = new_class do
          field :name
          after_update { ScratchPad.record 'run after_update' }
        end

        obj = klass_with_callback.create!(name: 'Alex')
        obj.name = 'Bob'

        described_class.execute do |txn|
          txn.save obj
        end

        expect(ScratchPad.recorded).to eql 'run after_update'
      end

      it 'runs around_update callback' do
        klass_with_callback = new_class do
          field :name
          around_update :around_update_callback

          def around_update_callback
            ScratchPad << 'start around_update'
            yield
            ScratchPad << 'finish around_update'
          end
        end

        obj = klass_with_callback.create!(name: 'Alex')
        ScratchPad.record []

        described_class.execute do |txn|
          txn.save obj
        end

        expect(ScratchPad.recorded).to eql ['start around_update', 'finish around_update']
      end

      it 'runs callbacks in the proper order' do
        obj = klass_with_all_callbacks.create!(name: 'John')
        obj.name = 'Bob'
        ScratchPad.record []

        described_class.execute do |txn|
          txn.save obj
        end

        expect(ScratchPad.recorded).to eql [
          'run before_validation',
          'run after_validation',
          'run before_save',
          'start around_save',
          'run before_update',
          'start around_update',
          'finish around_update',
          'run after_update',
          'finish around_save',
          'run after_save'
        ]
      end

      it 'runs only validation callbacks and skips all the other when validation fails' do
        klass_with_all_callbacks_and_validation = new_class do
          field :name

          validates :name, presence: true

          before_validation { ScratchPad << 'run before_validation' }
          after_validation { ScratchPad << 'run after_validation' }

          before_create { ScratchPad << 'run before_create' }
          after_create { ScratchPad << 'run after_create' }
          around_create :around_create_callback

          before_update { ScratchPad << 'run before_update' }
          after_update { ScratchPad << 'run after_update' }
          around_update :around_update_callback

          before_save { ScratchPad << 'run before_save' }
          after_save { ScratchPad << 'run after_save' }
          around_save :around_save_callback

          def around_create_callback
            ScratchPad << 'start around_create'
            yield
            ScratchPad << 'finish around_create'
          end

          def around_update_callback
            ScratchPad << 'start around_update'
            yield
            ScratchPad << 'finish around_update'
          end

          def around_save_callback
            ScratchPad << 'start around_save'
            yield
            ScratchPad << 'finish around_save'
          end
        end

        obj = klass_with_all_callbacks_and_validation.create!(name: 'John')
        obj.name = nil
        ScratchPad.record []

        expect {
          described_class.execute do |txn|
            txn.save obj
          end
        }.not_to change { klass_with_all_callbacks_and_validation.count }

        expect(ScratchPad.recorded).to eql [
          'run before_validation',
          'run after_validation',
        ]
      end

      it 'runs callbacks immediately' do
        obj = klass_with_all_callbacks.create!(name: 'John')
        obj.name = 'Bob'
        ScratchPad.clear
        callbacks = nil

        described_class.execute do |txn|
          txn.save obj

          callbacks = ScratchPad.recorded.dup
          ScratchPad.clear
        end

        expect(callbacks).to contain_exactly(
          'run before_validation',
          'run after_validation',
          'run before_save',
          'start around_save',
          'run before_update',
          'start around_update',
          'finish around_update',
          'run after_update',
          'finish around_save',
          'run after_save'
        )
        expect(ScratchPad.recorded).to eql []
      end

      it 'runs before and around callbacks before validating primary key' do
        klass_with_all_callbacks_and_composite_key = new_class do
          range :name

          before_validation { ScratchPad << 'run before_validation' }
          after_validation { ScratchPad << 'run after_validation' }

          before_create { ScratchPad << 'run before_create' }
          after_create { ScratchPad << 'run after_create' }
          around_create :around_create_callback

          before_update { ScratchPad << 'run before_update' }
          after_update { ScratchPad << 'run after_update' }
          around_update :around_update_callback

          before_save { ScratchPad << 'run before_save' }
          after_save { ScratchPad << 'run after_save' }
          around_save :around_save_callback

          def around_create_callback
            ScratchPad << 'start around_create'
            yield
            ScratchPad << 'finish around_create'
          end

          def around_update_callback
            ScratchPad << 'start around_update'
            yield
            ScratchPad << 'finish around_update'
          end

          def around_save_callback
            ScratchPad << 'start around_save'
            yield
            ScratchPad << 'finish around_save'
          end
        end

        obj = klass_with_all_callbacks_and_composite_key.create!(name: 'John')
        obj.name = nil
        ScratchPad.record []

        expect {
          expect {
            described_class.execute do |txn|
              txn.save obj
            end
          }.to raise_exception(Dynamoid::Errors::MissingRangeKey)
        }.not_to change { klass_with_all_callbacks_and_composite_key.count }

        expect(ScratchPad.recorded).to eql [
          'run before_validation',
          'run after_validation',
          'run before_save',
          'start around_save',
          'run before_update',
          'start around_update',
        ]
      end

      it 'runs after_commit callbacks' do
        klass_with_callback = new_class do
          field :name
          after_commit { ScratchPad << "after_commit #{id}" }
        end
        klass_with_callback.create_table
        obj = klass_with_callback.create!(id: '1')
        ScratchPad.record []

        described_class.execute do |t|
          obj.name = 'Updated'
          t.save(obj)
        end

        expect(ScratchPad.recorded).to contain_exactly('after_commit 1')
      end

      it 'runs after_rollback callbacks when exception is raised and aborts a transaction' do
        klass_with_callback = new_class do
          field :name
          after_rollback { ScratchPad << "after_rollback #{id}" }
        end
        klass_with_callback.create_table
        obj = klass_with_callback.create!(id: '1')
        ScratchPad.record []

        begin
          described_class.execute do |t|
            obj.name = 'Updated'
            t.save(obj)
            raise 'error'
          end
        rescue StandardError => e
          expect(e.message).to eq('error')
        end

        expect(ScratchPad.recorded).to contain_exactly('after_rollback 1')
      end

      it 'runs after_rollback callbacks when a transaction is rolled back' do
        klass_with_callback = new_class do
          field :name
          after_rollback { ScratchPad << "after_rollback #{id}" }
        end
        klass_with_callback.create_table

        klass.create!(id: 'unique_id')

        obj = klass_with_callback.create!(id: '1')
        ScratchPad.record []

        begin
          described_class.execute do |t|
            obj.name = 'Updated'
            t.save(obj)
            t.create klass, id: 'unique_id' # triggers rollback
          end
        rescue Aws::DynamoDB::Errors::TransactionCanceledException
          # ignore
        end

        expect(ScratchPad.recorded).to contain_exactly('after_rollback 1')
      end
    end
  end

  context 'when table arn is specified', remove_constants: [:Payment] do
    it 'uses given table ARN in requests instead of a table name', config: { create_table_on_save: false } do
      skip "dynamodb-local doesn't support this and returns 'Cannot do operations on a non-existent table'"
    end
  end

  # See https://github.com/Dynamoid/dynamoid/issues/885 for details
  context 'with Global Secondary Index' do
    let(:klass_with_gsi) do
      new_class do
        field :name
        field :age, :number

        global_secondary_index hash_key: :name, range_key: :age
      end
    end

    before do
      klass_with_gsi.create_table
    end

    context 'when new model' do
      it 'persists successfuly even if a field declared as a GSI primary key is set to nil' do
        obj = klass_with_gsi.new(name: nil, age: 42)

        expect {
          described_class.execute do |t|
            t.save obj
          end
        }.to change(klass_with_gsi, :count).by(1)

        obj_loaded = klass_with_gsi.last
        expect(obj_loaded.name).to eql nil
        expect(obj_loaded.age).to eql 42
      end

      it 'persists successfuly even if a field declared as a GSI sort key is set to nil' do
        obj = klass_with_gsi.new(name: 'Alex', age: nil)

        expect {
          described_class.execute do |t|
            t.save obj
          end
        }.to change(klass_with_gsi, :count).by(1)

        obj_loaded = klass_with_gsi.last
        expect(obj_loaded.name).to eql 'Alex'
        expect(obj_loaded.age).to eql nil
      end
    end

    context 'with persisted model' do
      it 'persists successfuly even if a field declared as a GSI primary key is set to nil' do
        obj = klass_with_gsi.create!(name: 'Alex', age: 42)
        obj.name = nil

        described_class.execute do |t|
          t.save obj
        end

        expect(obj.reload.name).to eql nil
      end

      it 'persists successfuly even if a field declared as a GSI sort key is set to nil' do
        obj = klass_with_gsi.create!(name: 'Alex', age: 42)
        obj.age = nil

        described_class.execute do |t|
          t.save obj
        end

        expect(obj.reload.age).to eql nil
      end
    end
  end

  describe '`store_attribute_with_nil_value` config option' do
    let(:klass) do
      new_class do
        field :age, :integer
      end
    end

    before do
      klass.create_table
    end

    context 'when true', config: { store_attribute_with_nil_value: true } do
      it 'keeps document attribute with nil when new model' do
        obj = klass.new(name: 'Alex', age: nil)
        described_class.execute { |t| t.save obj }
        expect(raw_attributes(obj)).to include(age: nil)
      end

      it 'keeps document attribute with nil when persisted model' do
        obj = klass.create!(name: 'Alex', age: 42)
        obj.age = nil
        described_class.execute { |t| t.save obj }
        expect(raw_attributes(obj)).to include(age: nil)
      end
    end

    context 'when false', config: { store_attribute_with_nil_value: false } do
      it 'does not keep document attribute with nil when new model' do
        obj = klass.new(name: 'Alex', age: nil)
        described_class.execute { |t| t.save obj }
        expect(raw_attributes(obj).keys).to contain_exactly(:id, :created_at, :updated_at)
      end

      it 'does not keep document attribute with nil when persisted model' do
        obj = klass.create!(name: 'Alex', age: 42)
        obj.age = nil
        described_class.execute { |t| t.save obj }
        expect(raw_attributes(obj).keys).to contain_exactly(:id, :created_at, :updated_at)
      end
    end

    context 'when by default', config: { store_attribute_with_nil_value: nil } do
      it 'does not keep document attribute with nil when new model' do
        obj = klass.new(name: 'Alex', age: nil)
        described_class.execute { |t| t.save obj }
        expect(raw_attributes(obj).keys).to contain_exactly(:id, :created_at, :updated_at)
      end

      it 'does not keep document attribute with nil when persisted model' do
        obj = klass.create!(name: 'Alex', age: 42)
        obj.age = nil
        described_class.execute { |t| t.save obj }
        expect(raw_attributes(obj).keys).to contain_exactly(:id, :created_at, :updated_at)
      end
    end
  end

  # see https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/ReservedWords.html
  it 'allows reserved words as attribute names when new record' do
    klass = new_class do
      field :name
    end
    klass.create_table

    obj = klass.new(name: 'Alex')
    described_class.execute do |t|
      t.save obj
    end

    expect(obj.reload.name).to eql 'Alex'
  end

  # see https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/ReservedWords.html
  it 'allows reserved words as attribute names when persisted model' do
    klass = new_class do
      field :name
    end

    obj = klass.create!(name: 'Original')
    obj.name = 'Updated'
    described_class.execute do |t|
      t.save obj
    end
    expect(obj.reload.name).to eql 'Updated'
  end

  # see https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/ReservedWords.html
  it 'allows reserved words as partition key and sort key when new record' do
    klass = new_class(partition_key: { name: :order, type: :string }) do
      range :connection, :string
      field :name
    end
    klass.create_table

    obj = klass.new(order: 'order-1', connection: 'conn-1', name: 'Alex')
    described_class.execute do |txn|
      txn.save obj
    end

    expect(obj.reload.name).to eql 'Alex'
  end

  # see https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/ReservedWords.html
  it 'allows reserved words as partition key and sort key when persisted model' do
    klass = new_class(partition_key: { name: :order, type: :string }) do
      range :connection, :string
      field :name
    end
    klass.create_table

    obj = klass.create!(order: 'order-1', connection: 'conn-1', name: 'Original')
    obj.name = 'Updated'
    described_class.execute do |txn|
      txn.save obj
    end

    expect(obj.reload.name).to eql 'Updated'
  end
end

describe Dynamoid::Transactions::Mutation, '#save!' do
  # The only difference in specs structure between #save and #save! is missing
  # a section for callbacks here

  let(:klass) do
    new_class do
      field :name
    end
  end

  let(:klass_with_validation) do
    new_class do
      field :name
      validates :name, length: { minimum: 4 }
    end
  end

  it 'persists a new model' do
    klass.create_table
    obj = klass.new(name: 'Alex')

    expect {
      described_class.execute do |txn|
        txn.save! obj
      end
    }.to change(klass, :count).by(1)

    obj_loaded = klass.find(obj.id)
    expect(obj_loaded.name).to eql 'Alex'
    expect(obj).to be_persisted
    expect(obj).not_to be_changed
  end

  it 'persists changes in already persisted model' do
    obj = klass.create!(name: 'Alex')
    obj.name = 'Alex [Updated]'

    described_class.execute do |txn|
      txn.save! obj
    end

    obj_loaded = klass.find(obj.id)
    expect(obj_loaded.name).to eql 'Alex [Updated]'
    expect(obj.changed?).to eql false
  end

  describe 'validation' do
    before do
      klass_with_validation.create_table
    end

    it 'returns true when model valid' do
      obj = klass_with_validation.new(name: 'oneone')
      expect(obj.valid?).to eql true

      result = nil
      described_class.execute do |txn|
        result = txn.save!(obj)
      end

      expect(result).to eql true
    end

    it 'raise DocumentNotValid when model invalid' do
      obj = klass_with_validation.new(name: 'one')
      expect(obj.valid?).to eql false

      expect {
        described_class.execute do |txn|
          txn.save! obj
        end
      }.to raise_error(Dynamoid::Errors::DocumentNotValid)
    end

    it 'persists an invalid model when validate: false option specified' do
      obj = klass_with_validation.new(name: 'one')
      expect(obj.valid?).to eql false

      expect {
        described_class.execute do |txn|
          txn.save! obj, validate: false
        end
      }.to change(klass_with_validation, :count).by(1)

      obj_loaded = klass_with_validation.find(obj.id)
      expect(obj_loaded.name).to eql 'one'

      expect(obj).to be_persisted
      expect(obj).not_to be_changed
    end

    it 'rolls back the whole transaction when a model to be created is invalid' do
      obj_invalid = klass_with_validation.new(name: 'one')
      obj_valid = klass_with_validation.new(name: 'twotwo')

      expect(obj_valid.valid?).to eql true
      expect(obj_invalid.valid?).to eql false

      expect {
        expect {
          described_class.execute do |txn|
            txn.save! obj_valid
            txn.save! obj_invalid
          end
        }.to raise_error(Dynamoid::Errors::DocumentNotValid)
      }.not_to change(klass_with_validation, :count)
    end

    it 'rolls back the whole transaction when a model to be saved is invalid' do
      obj_invalid = klass_with_validation.create!(name: 'oneone')
      obj_valid = klass_with_validation.create!(name: 'twotwo')

      obj_invalid.name = 'one'
      obj_valid.name = 'twotwotwo'
      expect(obj_valid.valid?).to eql true
      expect(obj_invalid.valid?).to eql false

      expect {
        described_class.execute do |txn|
          txn.save! obj_invalid
          txn.save! obj_valid
        end
      }.to raise_error(Dynamoid::Errors::DocumentNotValid)

      expect(obj_valid.reload.name).to eql 'twotwo'
      expect(obj_invalid.reload.name).to eql 'oneone'
    end
  end

  context 'when a callback aborts saving' do
    it 'aborts creation and raises RecordNotSaved if callback throws :abort' do
      if ActiveSupport.version < Gem::Version.new('5.0')
        skip "Rails 4.x and below don't support aborting with `throw :abort`"
      end

      klass = new_class do
        field :name
        before_create { throw :abort }
      end
      klass.create_table
      obj = klass.new(name: 'Alex')

      expect {
        expect {
          described_class.execute do |txn|
            txn.save! obj
          end
        }.to raise_error(Dynamoid::Errors::RecordNotSaved)
      }.not_to change { klass.count }

      expect(obj).not_to be_persisted
      expect(obj).to be_changed
    end

    it 'aborts updating and raises RecordNotSaved if callback throws :abort' do
      if ActiveSupport.version < Gem::Version.new('5.0')
        skip "Rails 4.x and below don't support aborting with `throw :abort`"
      end

      klass = new_class do
        field :name
        before_update { throw :abort }
      end
      obj = klass.create!(name: 'Alex')
      obj.name = 'Alex [Updated]'

      expect {
        expect {
          described_class.execute do |txn|
            txn.save! obj
          end
        }.to raise_error(Dynamoid::Errors::RecordNotSaved)
      }.not_to change { klass.find(obj.id).name }

      expect(obj).to be_changed
    end

    it 'rolls back the transaction when a model creation aborted by a callback' do
      if ActiveSupport.version < Gem::Version.new('5.0')
        skip "Rails 4.x and below don't support aborting with `throw :abort`"
      end

      klass_with_callback = new_class do
        field :name
        before_create { throw :abort }
      end
      klass = new_class do
        field :name
      end
      klass_with_callback.create_table
      klass.create_table

      obj = klass.new(name: 'Michael')
      obj_with_callback = klass_with_callback.new(name: 'Alex')

      expect {
        expect {
          described_class.execute do |txn|
            txn.save obj
            txn.save! obj_with_callback
          end
        }.to raise_error(Dynamoid::Errors::RecordNotSaved)
      }.not_to change { klass.count }

      expect(obj).not_to be_persisted
      expect(obj).to be_changed
      expect(obj_with_callback).not_to be_persisted
      expect(obj_with_callback).to be_changed
    end

    it 'rolls back the transaction when a model updating aborted by a callback' do
      if ActiveSupport.version < Gem::Version.new('5.0')
        skip "Rails 4.x and below don't support aborting with `throw :abort`"
      end

      klass_with_callback = new_class do
        field :name
        before_update { throw :abort }
      end
      klass = new_class do
        field :name
      end
      klass_with_callback.create_table
      klass.create_table

      obj = klass.new(name: 'Michael')
      obj_with_callback = klass_with_callback.create!(name: 'Alex')
      obj_with_callback.name = 'Alex [Updated]'

      expect {
        expect {
          described_class.execute do |txn|
            txn.save obj
            txn.save! obj_with_callback
          end
        }.to raise_error(Dynamoid::Errors::RecordNotSaved)
      }.not_to change { klass.count }

      expect(obj).not_to be_persisted
      expect(obj).to be_changed
      expect(obj_with_callback).to be_changed
    end
  end

  it 'rolls back the transaction when id of a model to create is not unique' do
    existing = klass.create!(name: 'Alex')
    obj = klass.new(name: 'Alex', id: existing.id)
    obj_to_create = nil

    expect {
      expect {
        described_class.execute do |txn|
          txn.save! obj
          obj_to_create = txn.create klass, name: 'Michael'
        end
      }.to raise_error(Aws::DynamoDB::Errors::TransactionCanceledException)
    }.not_to change(klass, :count)

    expect(klass.count).to eql 1
    expect(klass.all.to_a).to eql [existing]
    expect(obj_to_create).not_to be_persisted
    expect(obj_to_create).to be_changed
  end

  it 'does not roll back the transaction when a model to update was concurrently deleted' do
    obj_deleted = klass.create!(name: 'one')
    klass.find(obj_deleted.id).delete
    obj_deleted.name = 'one [updated]'
    obj_to_create = nil

    expect {
      described_class.execute do |txn|
        txn.save! obj_deleted
        obj_to_create = txn.create klass, name: 'two'
      end
    }.to change(klass, :count).by(2)

    expect(obj_to_create).to be_persisted
    expect(obj_to_create).not_to be_changed
  end

  it 'is marked as not persisted and is marked as changed at creation when the transaction rolled back' do
    obj = klass.new(name: 'Alex')

    expect {
      described_class.execute do |txn|
        txn.save! obj
        raise 'trigger rollback'
      end
    }.to raise_error('trigger rollback')

    expect(obj).not_to be_persisted
    expect(obj).to be_changed
  end

  it 'is marked as changed at updating when the transaction rolled back' do
    obj = klass.create!(name: 'Alex')
    obj.name = 'Alex [Updated]'

    expect {
      described_class.execute do |txn|
        txn.save! obj
        raise 'trigger rollback'
      end
    }.to raise_error('trigger rollback')

    expect(obj).to be_changed
  end

  context 'when primary key is of non-native DynamoDB type' do
    context 'when a new model' do
      it 'uses dumped value of partition key to update item' do
        klass = new_class(partition_key: { name: :published_on, type: :date }) do
          field :name
        end
        klass.create_table
        obj = klass.new(published_on: '2018-10-07'.to_date, name: 'Alex')

        described_class.execute do |txn|
          txn.save! obj
        end

        obj_loaded = klass.find(obj.published_on)
        expect(obj_loaded.name).to eql 'Alex'
      end

      it 'uses dumped value of sort key to update item' do
        klass = new_class do
          range :activated_on, :date
          field :name
        end
        klass.create_table
        obj = klass.new(activated_on: Date.today, name: 'Alex')

        described_class.execute do |txn|
          txn.save! obj
        end

        obj_loaded = klass.find(obj.id, range_key: obj.activated_on)
        expect(obj_loaded.name).to eql 'Alex'
      end
    end

    context 'when already persisted model' do
      it 'uses dumped value of partition key to update item' do
        klass = new_class(partition_key: { name: :published_on, type: :date }) do
          field :name
        end
        obj = klass.create!(published_on: '2018-10-07'.to_date, name: 'Alex')
        obj.name = 'Alex [Updated]'

        described_class.execute do |txn|
          txn.save! obj
        end

        expect(obj.reload.name).to eql('Alex [Updated]')
      end

      it 'uses dumped value of sort key to update item' do
        klass = new_class do
          range :activated_on, :date
          field :name
        end
        obj = klass.create!(activated_on: Date.today, name: 'Alex')
        obj.name = 'Alex [Updated]'

        described_class.execute do |txn|
          txn.save! obj
        end

        expect(obj.reload.name).to eql('Alex [Updated]')
      end
    end
  end

  context 'when table arn is specified', remove_constants: [:Payment] do
    it 'uses given table ARN in requests instead of a table name', config: { create_table_on_save: false } do
      skip "dynamodb-local doesn't support this and returns 'Cannot do operations on a non-existent table'"
    end
  end

  # See https://github.com/Dynamoid/dynamoid/issues/885 for details
  context 'with Global Secondary Index' do
    let(:klass_with_gsi) do
      new_class do
        field :name
        field :age, :number

        global_secondary_index hash_key: :name, range_key: :age
      end
    end

    before do
      klass_with_gsi.create_table
    end

    context 'when new model' do
      it 'persists successfuly even if a field declared as a GSI primary key is set to nil' do
        obj = klass_with_gsi.new(name: nil, age: 42)

        expect {
          described_class.execute do |t|
            t.save! obj
          end
        }.to change(klass_with_gsi, :count).by(1)

        obj_loaded = klass_with_gsi.last
        expect(obj_loaded.name).to eql nil
        expect(obj_loaded.age).to eql 42
      end

      it 'persists successfuly even if a field declared as a GSI sort key is set to nil' do
        obj = klass_with_gsi.new(name: 'Alex', age: nil)

        expect {
          described_class.execute do |t|
            t.save! obj
          end
        }.to change(klass_with_gsi, :count).by(1)

        obj_loaded = klass_with_gsi.last
        expect(obj_loaded.name).to eql 'Alex'
        expect(obj_loaded.age).to eql nil
      end
    end

    context 'with persisted model' do
      it 'persists successfuly even if a field declared as a GSI primary key is set to nil' do
        obj = klass_with_gsi.create!(name: 'Alex', age: 42)
        obj.name = nil

        described_class.execute do |t|
          t.save! obj
        end

        expect(obj.reload.name).to eql nil
      end

      it 'persists successfuly even if a field declared as a GSI sort key is set to nil' do
        obj = klass_with_gsi.create!(name: 'Alex', age: 42)
        obj.age = nil

        described_class.execute do |t|
          t.save! obj
        end

        expect(obj.reload.age).to eql nil
      end
    end
  end

  describe '`store_attribute_with_nil_value` config option' do
    let(:klass) do
      new_class do
        field :age, :integer
      end
    end

    before do
      klass.create_table
    end

    context 'when true', config: { store_attribute_with_nil_value: true } do
      it 'keeps document attribute with nil when new model' do
        obj = klass.new(name: 'Alex', age: nil)
        described_class.execute { |t| t.save! obj }
        expect(raw_attributes(obj)).to include(age: nil)
      end

      it 'keeps document attribute with nil when persisted model' do
        obj = klass.create!(name: 'Alex', age: 42)
        obj.age = nil
        described_class.execute { |t| t.save! obj }
        expect(raw_attributes(obj)).to include(age: nil)
      end
    end

    context 'when false', config: { store_attribute_with_nil_value: false } do
      it 'does not keep document attribute with nil when new model' do
        obj = klass.new(name: 'Alex', age: nil)
        described_class.execute { |t| t.save! obj }
        expect(raw_attributes(obj).keys).to contain_exactly(:id, :created_at, :updated_at)
      end

      it 'does not keep document attribute with nil when persisted model' do
        obj = klass.create!(name: 'Alex', age: 42)
        obj.age = nil
        described_class.execute { |t| t.save! obj }
        expect(raw_attributes(obj).keys).to contain_exactly(:id, :created_at, :updated_at)
      end
    end

    context 'when by default', config: { store_attribute_with_nil_value: nil } do
      it 'does not keep document attribute with nil when new model' do
        obj = klass.new(name: 'Alex', age: nil)
        described_class.execute { |t| t.save! obj }
        expect(raw_attributes(obj).keys).to contain_exactly(:id, :created_at, :updated_at)
      end

      it 'does not keep document attribute with nil when persisted model' do
        obj = klass.create!(name: 'Alex', age: 42)
        obj.age = nil
        described_class.execute { |t| t.save! obj }
        expect(raw_attributes(obj).keys).to contain_exactly(:id, :created_at, :updated_at)
      end
    end
  end
end
