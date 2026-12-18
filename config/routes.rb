Rails.application.routes.draw do
  # Define your application routes per the DSL in https://guides.rubyonrails.org/routing.html

  # Reveal health status on /up that returns 200 if the app boots with no exceptions, otherwise 500.
  # Can be used by load balancers and uptime monitors to verify that the app is live.
  get "up" => "rails/health#show", as: :rails_health_check

  # Render dynamic PWA files from app/views/pwa/*
  get "service-worker" => "rails/pwa#service_worker", as: :pwa_service_worker
  get "manifest" => "rails/pwa#manifest", as: :pwa_manifest

  root "meal_plans#index"

  resource :session, only: [ :new, :create, :destroy ]

  resources :dishes do
    collection do
      post :suggest_ingredients
    end
  end
  resources :ingredients

  resources :meal_plans, only: [ :index ] do
    collection do
      patch :update_day
      patch :update_week
      patch :toggle_slot_cooked
      post :copy_previous_week
    end
  end

  resource :shopping_list, only: [ :show ] do
    resources :checkoffs, only: [ :index ], controller: "shopping_list_checkoffs" do
      collection do
        post :sync
      end
    end
  end

  get "ai_chat", to: "ai_chat_sessions#show", as: :ai_chat

  resources :agent_runs, only: [ :index, :show, :create ] do
    member do
      post :approve
      delete :discard
    end
  end

  resources :ai_chat_sessions, only: [ :create, :destroy ] do
    member do
      patch :switch
      post :apply
      post :generate_menu
      patch :back_to_discussion
      delete :remove_shortlist_item
      delete :remove_rule
      post :accept_profile_suggestion
      post :dismiss_profile_suggestion
      post :apply_pantry
      delete :discard_pantry
      post :undo_pantry
    end
    resources :ai_chat_messages, only: [ :create ]
    resources :proposals, only: [], controller: "ai_chat_proposals" do
      member do
        post :apply
        delete :discard
        delete :remove_new_dish
        patch :toggle_change
      end
    end
  end

  namespace :pantry do
    resources :ingredients, only: [ :create, :update ], controller: "ingredients"
    resources :items, only: [ :create, :update, :destroy ], controller: "items"
    post :clear_stale, to: "ingredients#clear_stale"
    post :restock_from_shopping, to: "ingredients#restock_from_shopping"
  end

  resource :ai_copilot, only: [], controller: "ai_copilots" do
    get :export
    post :import
  end

  resources :api_keys, only: [ :index, :create, :destroy, :update ]
  get "settings", to: "settings#show"
  patch "settings/household", to: "settings#update_household", as: :update_household_settings
  patch "settings/pantry", to: "settings#update_pantry", as: :update_pantry_settings
  patch "settings/agent", to: "settings#update_agent", as: :update_agent_settings
  post "settings/agent/enqueue", to: "settings#enqueue_agent", as: :enqueue_agent_settings

  namespace :api, defaults: { format: :json } do
    namespace :v1 do
      resources :dishes, only: [ :index ] do
        collection do
          post :import
        end
      end
      resources :meal_plans, only: [ :index ] do
        collection do
          post :import
        end
      end
      resource :pantry, only: [ :show, :create ], controller: "pantry"
    end
  end
end
